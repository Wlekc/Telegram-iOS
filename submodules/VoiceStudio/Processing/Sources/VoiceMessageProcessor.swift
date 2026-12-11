import Foundation
import VoiceStudioAudioEngine
import VoiceStudioAudioIO
import VoiceStudioVoiceProfiles

/// Everything one character-voice conversion needs, assembled by the coordinator at processing
/// time and thrown away right after: where the model lives, its optional retrieval index, the
/// pitch transpose in semitones (the resolved profile's pitch setting), and — for voices
/// converted from `.pth` on-device — the HuBERT/RMVPE engine graphs and the generator's sample
/// rate. A plain imported `.onnx` graph leaves the engine URLs nil and runs as one waveform
/// graph instead.
public struct CharacterModelRequest {
    public let modelURL: URL
    public let indexURL: URL?
    public let pitchSemitones: Float
    /// Content-encoder graph (HuBERT/ContentVec). Non-nil selects the three-stage pipeline.
    public let hubertURL: URL?
    /// Pitch-estimator graph (RMVPE). Used together with `hubertURL`.
    public let rmvpeURL: URL?
    /// Generator output rate for the three-stage pipeline (32000/40000/48000).
    public let modelSampleRate: Int
    /// Retrieval-index blend 0...1 (0.75 is the RVC community default).
    public let indexRate: Float

    public init(modelURL: URL, indexURL: URL?, pitchSemitones: Float, hubertURL: URL? = nil, rmvpeURL: URL? = nil, modelSampleRate: Int = 48000, indexRate: Float = 0.75) {
        self.modelURL = modelURL
        self.indexURL = indexURL
        self.pitchSemitones = pitchSemitones
        self.hubertURL = hubertURL
        self.rmvpeURL = rmvpeURL
        self.modelSampleRate = modelSampleRate
        self.indexRate = indexRate
    }
}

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
        /// User-facing explanation for a failure, set when the caller should show one. The bytes
        /// are already the safe fallback; this is only about telling the human what happened.
        public let statusText: String?
        /// Measured processing time, in milliseconds.
        public let durationMilliseconds: Double
        /// Measured peak memory growth, in bytes.
        public let peakMemoryBytes: Int
        /// Whether a voice-conversion model ran.
        public let usedModel: Bool

        public init(data: Data, isOriginal: Bool, reason: ProcessingFailure?, statusText: String? = nil, durationMilliseconds: Double, peakMemoryBytes: Int, usedModel: Bool) {
            self.data = data
            self.isOriginal = isOriginal
            self.reason = reason
            self.statusText = statusText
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
        /// The profile that applies, or nil for "do not process, send the original" unless a
        /// character model is requested, in which case the profile only supplies pitch/volume.
        public let profile: VoiceProfile?
        /// A character-voice (ONNX) conversion request. When present it takes the conversion
        /// path instead of the effect path; the session lives only for this one call.
        public let characterModel: CharacterModelRequest?
        /// The processing mode. Retained for profile persistence; the simple engine runs the
        /// same offline path for every mode.
        public var mode: ProcessingMode
        /// Whether the device has been asked to economise. The simple effect is cheap enough
        /// that this no longer changes the path; it is kept so callers do not sprout variants.
        public var lowPower: Bool

        public init(original: Data, profile: VoiceProfile?, characterModel: CharacterModelRequest? = nil, mode: ProcessingMode = .studio, lowPower: Bool = false) {
            self.original = original
            self.profile = profile
            self.characterModel = characterModel
            self.mode = mode
            self.lowPower = lowPower
        }
    }

    public let configuration: AudioEngine.Configuration
    /// The ONNX character conversion, injected by the app layer. It lives outside this module
    /// so the host tests (macOS) never link the iOS ONNX Runtime xcframework; when nil, a
    /// character request fails soft to the original bytes.
    private let characterConverter: ((CharacterModelRequest, [Float], Double) -> [Float]?)?

    public init(configuration: AudioEngine.Configuration = AudioEngine.Configuration(), characterConverter: ((CharacterModelRequest, [Float], Double) -> [Float]?)? = nil) {
        self.configuration = configuration
        self.characterConverter = characterConverter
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

        func failure(_ reason: ProcessingFailure, _ statusText: String) -> Result {
            return Result(
                data: input.original,
                isOriginal: true,
                reason: reason,
                statusText: statusText,
                durationMilliseconds: Date().timeIntervalSince(startedAt) * 1000,
                peakMemoryBytes: max(0, AudioEngine.currentMemoryUsage() - memoryBefore),
                usedModel: false
            )
        }

        // The effect path needs a profile; the character path does not (the profile, when one
        // resolves, only contributes pitch transpose and volume). With neither, or with an
        // identity effect and no model, the original is the processed version by definition —
        // and skipping the decode entirely is the cheapest possible "Original" mode.
        let effect: VoiceEffectSettings
        if input.characterModel == nil {
            guard let profile = input.profile else {
                return Result(data: input.original, isOriginal: true, reason: nil, durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: false)
            }
            effect = VoiceEffectSettings(pitchSemitones: profile.effect.pitchSemitones, formantRatio: profile.effect.formantRatio, volumeDb: profile.effect.volumeDb)
            guard !effect.isIdentity else {
                return Result(data: input.original, isOriginal: true, reason: nil, durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: false)
            }
        } else {
            effect = .identity
        }

        let decoded: DecodedAudio
        do {
            decoded = try OggOpusCodec.decode(data: input.original)
        } catch {
            return failure(.decodeFailed, "Voice Studio could not read this recording; the original will be sent.")
        }

        let engine = AudioEngine(configuration: self.configuration)

        // Character path: ONNX conversion in <=30 s segments, session created and destroyed
        // inside the converter. Any failure is the original bytes plus a message, never a
        // partial conversion. The profile's volume (only) still applies afterwards.
        if let characterModel = input.characterModel {
            guard let converter = self.characterConverter,
                  let converted = converter(characterModel, decoded.samples, decoded.sampleRate) else {
                return failure(.processingFailed, "The character voice model could not process this recording; the original will be sent.")
            }
            var samples = converted
            if let profile = input.profile, abs(profile.effect.volumeDb) >= 0.01 {
                let volumeOnly = VoiceEffectSettings(volumeDb: profile.effect.volumeDb)
                if let adjusted = engine.process(samples: samples, sampleRate: decoded.sampleRate, effect: volumeOnly).samples {
                    samples = adjusted
                }
            }
            let encoded: Data
            do {
                encoded = try OggOpusCodec.encode(samples: samples, sampleRate: decoded.sampleRate)
            } catch {
                return failure(.encodeFailed, "Voice Studio could not encode the result; the original will be sent.")
            }
            progress?(1.0)
            return Result(
                data: encoded,
                isOriginal: false,
                reason: nil,
                durationMilliseconds: Date().timeIntervalSince(startedAt) * 1000,
                peakMemoryBytes: max(0, AudioEngine.currentMemoryUsage() - memoryBefore),
                usedModel: true
            )
        }
        let engineResult = engine.process(samples: decoded.samples, sampleRate: decoded.sampleRate, effect: effect)

        if let engineError = engineResult.error {
            switch engineError {
            case .outOfMemory:
                return failure(.outOfMemory, "This recording is too long to process; the original will be sent.")
            case .cancelled:
                return failure(.cancelled, "Processing was cancelled; the original will be sent.")
            }
        }

        guard let processed = engineResult.samples, !processed.isEmpty else {
            return failure(.processingFailed, "Voice Studio processing failed; the original will be sent.")
        }

        let encoded: Data
        do {
            encoded = try OggOpusCodec.encode(samples: processed, sampleRate: decoded.sampleRate)
        } catch {
            // The DSP ran but the re-encode failed. The original is still a valid file, so send it.
            return failure(.encodeFailed, "Voice Studio could not encode the result; the original will be sent.")
        }

        progress?(1.0)
        return Result(
            data: encoded,
            isOriginal: false,
            reason: nil,
            durationMilliseconds: engineResult.durationMilliseconds,
            peakMemoryBytes: engineResult.peakMemoryBytes,
            usedModel: false
        )
    }

    /// Whether the pipeline would do anything for the given input, without running it.
    public func canProcess(_ input: Input) -> Bool {
        if input.characterModel != nil {
            return true
        }
        guard let profile = input.profile else { return false }
        return !profile.effect.isIdentity
    }
}

/// The single global instance. Voice Studio has one processor because processing must never run
/// two heavy jobs at once — a second call would double the peak memory and could be what tips a
/// phone over.
public enum VoiceMessageProcessing {
    public static let shared = VoiceMessageProcessor()
}
