import Foundation
import VoiceStudioAudioEngine
import VoiceStudioAudioIO
import VoiceStudioCoreMLRuntime
import VoiceStudioVoiceProfiles

/// Turns a Telegram voice message into its Voice Studio version.
///
/// This is the one place the whole pipeline is expressed as a contract: take the original bytes and
/// the profile that applies to the chat, return the processed bytes. The contract the rest of
/// Voice Studio depends on is in `process`: it never refuses to hand back audio. Either it returns
/// processed audio, or it returns the original bytes it was given. The original is therefore always
/// available to send, and a processing failure is a change of bytes, never a loss of the message.
public final class VoiceMessageProcessor: @unchecked Sendable {
    public struct Result {
        /// The bytes to send. On success this is the processed audio; on any failure this is the
        /// original bytes, which the caller stored independently before calling.
        public let data: Data
        /// Whether the result was the original, unprocessed bytes.
        public let isOriginal: Bool
        /// Why the processed version is not the one sent, if any. Nil on success.
        public let reason: ProcessingFailure?
        /// Measured processing time, in milliseconds.
        public let durationMilliseconds: Double
        /// Measured peak memory growth, in bytes.
        public let peakMemoryBytes: Int
        /// Whether a voice-conversion model ran.
        public let usedModel: Bool

        public init(data: Data, isOriginal: Bool, reason: ProcessingFailure?, durationMilliseconds: Double, peakMemoryBytes: Int, usedModel: Bool) {
            self.data = data
            self.isOriginal = isOriginal
            self.reason = reason
            self.durationMilliseconds = durationMilliseconds
            self.peakMemoryBytes = peakMemoryBytes
            self.usedModel = usedModel
        }
    }

    public enum ProcessingFailure: Equatable {
        case decodeFailed
        case encodeFailed
        case unsupportedMode
        case outOfMemory
        case processingFailed
        case cancelled
    }

    public struct Input {
        /// The original voice message, Opus/Ogg bytes.
        public let original: Data
        /// The profile that applies, or nil for "do not process, send the original".
        public let profile: VoiceProfile?
        /// The loaded model, or nil for DSP-only processing.
        public let model: CoreMLRuntime.LoadedModel?
        /// The processing mode. The caller must not pass `.realtime` unless it has been verified.
        public var mode: ProcessingMode
        /// Whether the device has been asked to economise. When set, the processor takes the
        /// cheapest path that still produces output, and refuses a mode it cannot meet.
        public var lowPower: Bool

        public init(original: Data, profile: VoiceProfile?, model: CoreMLRuntime.LoadedModel? = nil, mode: ProcessingMode = .studio, lowPower: Bool = false) {
            self.original = original
            self.profile = profile
            self.model = model
            self.mode = mode
            self.lowPower = lowPower
        }
    }

    public let configuration: AudioEngine.Configuration
    private let runtime: CoreMLRuntime

    public init(configuration: AudioEngine.Configuration = AudioEngine.Configuration(), runtime: CoreMLRuntime = CoreMLRuntime()) {
        self.configuration = configuration
        self.runtime = runtime
    }

    /// Process one voice message.
    ///
    /// The result's `data` is guaranteed to be non-empty and to be a valid, sendable audio file:
    /// either the processed message, or the original on any failure. The caller's only remaining
    /// job is to decide whether to send the processed version or, on failure, the original — and it
    /// holds the original before calling, so it never even has to.
    public func process(_ input: Input, progress: ((Float) -> Void)? = nil) -> Result {
        let startedAt = Date()
        let memoryBefore = AudioEngine.currentMemoryUsage()

        // No profile, or a profile with an empty chain and no model: there is nothing to do, so the
        // original is the processed version by definition.
        guard let profile = input.profile else {
            return Result(data: input.original, isOriginal: true, reason: nil, durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: false)
        }

        let chain = profile.makeChain()
        let mode = input.mode

        let engine = AudioEngine(
            configuration: AudioEngine.Configuration(
                mode: mode,
                sampleRate: self.configuration.sampleRate,
                maximumDuration: self.configuration.maximumDuration,
                allowsModel: !input.lowPower
            ),
            converter: self.makeConverter(model: input.model, lowPower: input.lowPower)
        )

        guard engine.canRun(mode: mode, chain: chain) else {
            // The mode cannot run this chain — e.g. a REAL-TIME chain that needs a whole-recording
            // effect. The original is sent, and the failure is recorded for the UI, not hidden.
            return Result(data: input.original, isOriginal: true, reason: .unsupportedMode, durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: false)
        }

        let decoded: DecodedAudio
        do {
            decoded = try OggOpusCodec.decode(data: input.original)
        } catch {
            return Result(data: input.original, isOriginal: true, reason: .decodeFailed, durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: false)
        }

        let conversionModel = input.model.map {
            VoiceConversionModel(
                identifier: $0.identifier,
                inputSampleRate: OggOpusCodec.voiceMessageSampleRate,
                outputSampleRate: OggOpusCodec.voiceMessageSampleRate
            )
        }

        let engineResult = engine.process(
            samples: decoded.samples,
            sampleRate: decoded.sampleRate,
            chain: chain,
            model: conversionModel
        ) { fraction in
            progress?(fraction * 0.9)
        }

        if let failure = engineResult.error {
            return Result(
                data: input.original,
                isOriginal: true,
                reason: self.map(failure),
                durationMilliseconds: Date().timeIntervalSince(startedAt) * 1000,
                peakMemoryBytes: AudioEngine.currentMemoryUsage() - memoryBefore,
                usedModel: engineResult.usedModel
            )
        }

        guard let processed = engineResult.samples else {
            return Result(
                data: input.original,
                isOriginal: true,
                reason: .processingFailed,
                durationMilliseconds: Date().timeIntervalSince(startedAt) * 1000,
                peakMemoryBytes: AudioEngine.currentMemoryUsage() - memoryBefore,
                usedModel: engineResult.usedModel
            )
        }

        let encoded: Data
        do {
            encoded = try OggOpusCodec.encode(samples: processed, sampleRate: decoded.sampleRate)
        } catch {
            // The DSP ran but the re-encode failed. The original is still a valid file, so send it.
            return Result(
                data: input.original,
                isOriginal: true,
                reason: .encodeFailed,
                durationMilliseconds: Date().timeIntervalSince(startedAt) * 1000,
                peakMemoryBytes: AudioEngine.currentMemoryUsage() - memoryBefore,
                usedModel: engineResult.usedModel
            )
        }

        progress?(1.0)
        return Result(
            data: encoded,
            isOriginal: false,
            reason: nil,
            durationMilliseconds: engineResult.durationMilliseconds,
            peakMemoryBytes: engineResult.peakMemoryBytes,
            usedModel: engineResult.usedModel
        )
    }

    /// Whether the whole pipeline can run for the given input, without running it.
    ///
    /// The UI calls this to decide whether to show the "process" affordance at all: it must not
    /// offer a mode it cannot meet, and must not offer processing when the device has been asked to
    /// economise and a model is required.
    public func canProcess(_ input: Input) -> Bool {
        guard let profile = input.profile else { return false }
        let chain = profile.makeChain()
        let engine = AudioEngine(
            configuration: AudioEngine.Configuration(mode: input.mode, sampleRate: self.configuration.sampleRate, maximumDuration: self.configuration.maximumDuration, allowsModel: !input.lowPower),
            converter: self.makeConverter(model: input.model, lowPower: input.lowPower)
        )
        return engine.canRun(mode: input.mode, chain: chain)
    }

    private func makeConverter(model: CoreMLRuntime.LoadedModel?, lowPower: Bool) -> VoiceConverting? {
        guard let model = model else { return nil }
        let preference: CoreMLRuntime.ComputePreference = lowPower ? .cpuOnly : .automatic
        return VoiceConversionAdapter(runtime: self.runtime, model: model, computePreference: preference)
    }

    private func map(_ error: AudioEngineError) -> ProcessingFailure {
        switch error {
        case .unsupportedMode: return .unsupportedMode
        case .modelRequired: return .processingFailed
        case .outOfMemory: return .outOfMemory
        case .cancelled: return .cancelled
        }
    }
}

/// The single global instance. Voice Studio has one processor because the device has one Neural
/// Engine, and because processing must never run two heavy jobs at once — a second call would
/// double the peak memory and could be what tips a phone over.
public enum VoiceMessageProcessing {
    public static let shared = VoiceMessageProcessor()
}
