import Foundation
import Accelerate

/// The processing modes. Each is a trade-off the user chooses explicitly, and the UI must not
/// present a mode as available unless the engine can actually run it on this device.
public enum ProcessingMode: String, CaseIterable, Codable {
    /// Full quality: the whole recording is processed offline, effects may be non-realtime, silence
    /// removal is allowed, and the AI model runs if one is loaded.
    case studio
    /// Reduced quality for a fast turnaround: shorter FFT windows, no look-ahead, the model runs at
    /// its smallest supported configuration.
    case quick
    /// Streaming, for monitoring while recording. Hidden from the UI unless the whole effect chain
    /// reports realtime support and the engine has been verified on this device.
    case realtime

    public var displayName: String {
        switch self {
        case .studio: return "Studio"
        case .quick: return "Quick"
        case .realtime: return "Real-Time"
        }
    }
}

public enum AudioEngineError: Error, Equatable {
    case unsupportedMode(ProcessingMode)
    case modelRequired
    case outOfMemory
    case cancelled
}

/// Runs a voice recording through an effect chain and, optionally, a voice-conversion model.
///
/// The engine is deliberately not a singleton and holds no global state: a `VoiceProfile` carries
/// the chain, the engine runs it, and two recordings in flight do not interfere. Everything it does
/// is deterministic given the same input, chain and mode, which is what makes the tests meaningful.
public final class AudioEngine: @unchecked Sendable {
    /// The rate Telegram records voice messages at, restated here so the engine does not depend on
    /// the codec module (which depends on *it*).
    public static let voiceMessageSampleRate: Double = 48000

    public struct Configuration {
        public var mode: ProcessingMode
        public var sampleRate: Double
        /// Cap on the input length, in seconds, beyond which processing is refused rather than
        /// risking the memory limit. Telegram itself caps voice messages at 20 minutes (the
        /// recording UI enforces it), so the default is generous.
        public var maximumDuration: Double
        /// Whether the caller is prepared to run a voice-conversion model. When false the engine
        /// uses only DSP, which is the fallback path and must always work.
        public var allowsModel: Bool

        public init(mode: ProcessingMode = .studio, sampleRate: Double = AudioEngine.voiceMessageSampleRate, maximumDuration: Double = 1200, allowsModel: Bool = true) {
            self.mode = mode
            self.sampleRate = sampleRate
            self.maximumDuration = maximumDuration
            self.allowsModel = allowsModel
        }
    }

    /// The outcome of one run. Always carries enough for the caller to fall back to the original.
    public struct Result {
        /// The processed samples, or nil when processing was refused or failed.
        public let samples: [Float]?
        /// Why processing did not produce output. Nil on success.
        public let error: AudioEngineError?
        /// Wall-clock milliseconds the run took, for the Performance section of the UI.
        public let durationMilliseconds: Double
        /// Peak resident growth during the run, in bytes. Measured, not estimated — the UI must not
        /// show numbers the engine did not observe.
        public let peakMemoryBytes: Int
        /// Whether a voice-conversion model actually ran.
        public let usedModel: Bool

        public static let skipped = Result(samples: nil, error: .unsupportedMode(.studio), durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: false)

        public init(samples: [Float]?, error: AudioEngineError?, durationMilliseconds: Double, peakMemoryBytes: Int, usedModel: Bool) {
            self.samples = samples
            self.error = error
            self.durationMilliseconds = durationMilliseconds
            self.peakMemoryBytes = peakMemoryBytes
            self.usedModel = usedModel
        }
    }

    public let configuration: Configuration
    private let converter: VoiceConverting?

    /// - Parameter converter: injected rather than owned, so the engine can be tested with a fake
    ///   that succeeds or fails on demand — the fallback path is the important one to test.
    public init(configuration: Configuration = Configuration(), converter: VoiceConverting? = nil) {
        self.configuration = configuration
        self.converter = converter
    }

    /// Whether this engine can run the given mode with the given chain.
    ///
    /// REAL-TIME is reported as available only when every effect in the chain says it supports it,
    /// *and* a converter (if any) does too. The UI queries this instead of assuming: the spec is
    /// explicit that a mode must not be shown as working until it is.
    public func canRun(mode: ProcessingMode, chain: AudioEffectChain) -> Bool {
        switch mode {
        case .studio, .quick:
            return true
        case .realtime:
            guard chain.supportsRealtime else { return false }
            if let converter = self.converter {
                return converter.supportsRealtime
            }
            return true
        }
    }

    /// Process a decoded recording.
    ///
    /// Never throws for an ordinary processing failure: a failure returns `Result` with an error
    /// and nil samples, and the caller sends the original. This is the contract that makes "an
    /// error in processing must not prevent sending the original" structurally true rather than a
    /// convention every call site has to remember.
    public func process(samples input: [Float], sampleRate: Double, chain: AudioEffectChain, model: VoiceConversionModel? = nil, progress: ((Float) -> Void)? = nil) -> Result {
        let startedAt = Date()
        let memoryBefore = Self.currentMemoryUsage()

        guard self.canRun(mode: self.configuration.mode, chain: chain) else {
            return Result(samples: nil, error: .unsupportedMode(self.configuration.mode), durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: false)
        }

        let duration = Double(input.count) / max(sampleRate, 1)
        if duration > self.configuration.maximumDuration {
            // Refuse rather than attempt: a 20-minute recording through a spectral chain is well
            // past the point where a phone should be holding it in RAM.
            return Result(samples: nil, error: .outOfMemory, durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: false)
        }

        guard !input.isEmpty else {
            return Result(samples: [], error: nil, durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: false)
        }

        var samples = input
        var usedModel = false

        do {
            // Stage 1: voice conversion, when a model is loaded and allowed. It runs first because
            // it changes the timbre; the effects that follow then shape the converted voice, which
            // is what a user expects from a profile ("robot voice, but compressed and EQ'd").
            if let model = model, self.configuration.allowsModel, let converter = self.converter {
                let converted = try converter.convert(samples: samples, sampleRate: sampleRate, model: model, mode: self.configuration.mode)
                samples = converted
                usedModel = true
                progress?(0.6)
            } else {
                progress?(0.2)
            }

            // Stage 2: the DSP chain. Reset first so no state leaks between recordings.
            chain.reset()
            try self.runChain(chain, samples: &samples, sampleRate: sampleRate)
            progress?(1.0)
        } catch let error as AudioEngineError {
            return Result(samples: nil, error: error, durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: usedModel)
        } catch {
            // An unexpected error is still a non-failure for the caller: nil samples means "send the
            // original", which is always safe.
            return Result(samples: nil, error: .cancelled, durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: usedModel)
        }

        let elapsed = Date().timeIntervalSince(startedAt) * 1000
        let memoryAfter = Self.currentMemoryUsage()
        return Result(
            samples: samples,
            error: nil,
            durationMilliseconds: elapsed,
            peakMemoryBytes: max(0, memoryAfter - memoryBefore),
            usedModel: usedModel
        )
    }

    /// Run the chain, honouring the mode's restrictions.
    ///
    /// In QUICK mode look-ahead is stripped from effects that offer it, because the whole point of
    /// the mode is latency: the compressor's look-ahead is disabled by setting it to zero rather
    /// than by skipping the effect, so the sound stays close to what STUDIO gives.
    private func runChain(_ chain: AudioEffectChain, samples: inout [Float], sampleRate: Double) throws {
        let effects = chain.effects

        if self.configuration.mode == .quick {
            for effect in effects {
                if effect.identifier == "compressor" {
                    effect.setParameter(identifier: "lookahead", value: 0)
                }
            }
        }

        for effect in effects {
            if case ProcessingMode.realtime = self.configuration.mode, !effect.supportsRealtime {
                throw AudioEngineError.unsupportedMode(.realtime)
            }
            effect.process(&samples, sampleRate: sampleRate)
        }
    }

    /// Resident memory used by this process, in bytes.
    ///
    /// Measured from `task_info`, not estimated: the Performance section shows this number, and a
    /// guessed figure would be worse than none.
    public static func currentMemoryUsage() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer -> kern_return_t in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.resident_size)
    }
}

/// The seam between the DSP engine and the Core ML voice-conversion model.
///
/// Declared as a protocol so the engine can be tested with a converter that always fails, which is
/// how the "processing failed, send the original" path is verified.
public protocol VoiceConverting: AnyObject {
    var supportsRealtime: Bool { get }
    func convert(samples: [Float], sampleRate: Double, model: VoiceConversionModel, mode: ProcessingMode) throws -> [Float]
}

/// A loaded, validated model. The concrete type lives in the CoreML module; this is the shape the
/// engine needs, so the engine does not depend on Core ML being present.
public final class VoiceConversionModel {
    public let identifier: String
    public let inputSampleRate: Double
    public let outputSampleRate: Double

    public init(identifier: String, inputSampleRate: Double, outputSampleRate: Double) {
        self.identifier = identifier
        self.inputSampleRate = inputSampleRate
        self.outputSampleRate = outputSampleRate
    }
}
