import Foundation
import Accelerate

/// The processing modes, kept for profile persistence compatibility. Offline processing of a
/// finished recording is the only path Voice Studio runs; the mode no longer changes the DSP,
/// because the simple pitch/formant/volume engine has no realtime variant to offer or hide.
public enum ProcessingMode: String, CaseIterable, Codable {
    case studio
    case quick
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
    case outOfMemory
    case cancelled
}

/// Runs one decoded recording through the simple voice effect (pitch, formant, volume).
///
/// Deliberately stateless beyond its configuration: a `VoiceProfile` carries the settings, the
/// engine applies them, and two recordings never share state. Failures return a `Result` with an
/// error and no samples; the caller then sends the original bytes, which is the contract that
/// makes a processing failure structurally unable to lose a recording.
public final class AudioEngine: @unchecked Sendable {
    /// The rate Telegram records voice messages at, restated here so the engine does not depend on
    /// the codec module (which depends on *it*).
    public static let voiceMessageSampleRate: Double = 48000

    public struct Configuration {
        public var sampleRate: Double
        /// Cap on the input length, in seconds, beyond which processing is refused rather than
        /// risking the memory limit. Telegram caps voice messages well below this.
        public var maximumDuration: Double

        public init(sampleRate: Double = AudioEngine.voiceMessageSampleRate, maximumDuration: Double = 1200) {
            self.sampleRate = sampleRate
            self.maximumDuration = maximumDuration
        }
    }

    /// The outcome of one run. Always carries enough for the caller to fall back to the original.
    public struct Result {
        /// The processed samples, or nil when processing was refused.
        public let samples: [Float]?
        /// Why processing did not produce output. Nil on success.
        public let error: AudioEngineError?
        /// Wall-clock milliseconds the run took, measured rather than estimated.
        public let durationMilliseconds: Double
        /// Peak resident growth during the run, in bytes, measured from `task_info`.
        public let peakMemoryBytes: Int

        public init(samples: [Float]?, error: AudioEngineError?, durationMilliseconds: Double, peakMemoryBytes: Int) {
            self.samples = samples
            self.error = error
            self.durationMilliseconds = durationMilliseconds
            self.peakMemoryBytes = peakMemoryBytes
        }
    }

    public let configuration: Configuration

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    /// Whether this engine can run a recording of the given length. The DSP itself has no mode
    /// restrictions any more — pitch/formant/volume run on any length the memory cap allows.
    public func canRun(sampleCount: Int, sampleRate: Double) -> Bool {
        let duration = Double(sampleCount) / max(sampleRate, 1)
        return duration <= self.configuration.maximumDuration && sampleCount > 0
    }

    /// Process a decoded recording. Never throws: a refusal is a `Result` with nil samples.
    public func process(samples input: [Float], sampleRate: Double, effect: VoiceEffectSettings) -> Result {
        let startedAt = Date()
        let memoryBefore = Self.currentMemoryUsage()

        guard !input.isEmpty else {
            return Result(samples: [], error: nil, durationMilliseconds: 0, peakMemoryBytes: 0)
        }
        guard self.canRun(sampleCount: input.count, sampleRate: sampleRate) else {
            return Result(samples: nil, error: .outOfMemory, durationMilliseconds: 0, peakMemoryBytes: 0)
        }

        let processed = VoiceEffectProcessor.process(input, sampleRate: sampleRate, effect: effect)

        let elapsed = Date().timeIntervalSince(startedAt) * 1000
        let memoryAfter = Self.currentMemoryUsage()
        return Result(
            samples: processed,
            error: nil,
            durationMilliseconds: elapsed,
            peakMemoryBytes: max(0, memoryAfter - memoryBefore)
        )
    }

    /// Resident memory used by this process, in bytes, from `task_info`.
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
