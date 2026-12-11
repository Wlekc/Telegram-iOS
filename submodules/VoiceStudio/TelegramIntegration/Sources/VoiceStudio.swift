import Foundation
import SwiftSignalKit
import VoiceStudioAudioEngine
import VoiceStudioAudioIO
import VoiceStudioModelManager
import VoiceStudioVoiceProfiles
import VoiceStudioProcessing
import VoiceStudioRVCOnnx

/// What a recording goes through before it is sent. `.effect` (the default) applies the resolved
/// profile's pitch/formant/volume; `.character` runs the selected ONNX voice model; `.original`
/// sends the recording untouched even while Voice Studio is enabled.
public enum VoiceStudioProcessingSource: String, CaseIterable {
    case effect
    case character
    case original

    public var displayName: String {
        switch self {
        case .effect: return "Effect"
        case .character: return "Character Voice"
        case .original: return "Original"
        }
    }
}

/// The single object the rest of Telegram talks to.
///
/// It owns the stores (profiles, models) and exposes them through one interface, so the settings
/// screen and the recording hook never reach into a module directly. That is what keeps the
/// integration a thin seam: if the internal design changes, only this file changes, not a dozen
/// call sites scattered through `TelegramUI` and `TelegramCore`.
public final class VoiceStudio: @unchecked Sendable {
    public let profiles: VoiceProfileStore
    public let models: ModelManager
    private let processor: VoiceMessageProcessor

    private let queue = DispatchQueue(label: "VoiceStudio.Coordinator")
    private var lowPower: Bool = false

    /// The single global instance. There is one coordinator because processing must not run two
    /// heavy jobs at once.
    public static let shared = VoiceStudio()

    /// `UserDefaults` key for the master switch. The standard suite, not a shared one: a
    /// sideloaded install has no app group, and this flag only ever needs to be read by the app
    /// itself.
    private static let enabledKey = "voiceStudio.isEnabled"
    private static let sourceKey = "voiceStudio.processingSource"
    private static let characterModelKey = "voiceStudio.characterModelIdentifier"

    public init(
        profiles: VoiceProfileStore = VoiceProfileStore(),
        models: ModelManager = ModelManager()
    ) {
        self.profiles = profiles
        self.models = models
        let configuration = AudioEngine.Configuration()
        self.processor = VoiceMessageProcessor(
            configuration: configuration,
            characterConverter: { request, samples, sampleRate in
                RVCOnnxConverter.convert(samples: samples, sampleRate: sampleRate, request: request)
            }
        )
    }

    // MARK: - On/off

    /// Whether Voice Studio is enabled at all. When off, every hook returns "send the original"
    /// without touching the recording, which is the spec's requirement that turning it off changes
    /// nothing about how Telegram behaves.
    ///
    /// The value is persisted in `UserDefaults.standard`: the switch is a preference, not session
    /// state, so it survives a relaunch instead of resetting to off every time the app starts.
    public var isEnabled: Bool {
        get { self.queue.sync { UserDefaults.standard.bool(forKey: VoiceStudio.enabledKey) } }
        set { self.queue.sync { UserDefaults.standard.set(newValue, forKey: VoiceStudio.enabledKey) } }
    }

    public var isLowPower: Bool {
        get { self.queue.sync { self.lowPower } }
        set { self.queue.sync { self.lowPower = newValue } }
    }

    /// What recordings go through. Persisted like the master switch, and `.effect` by default:
    /// the character-voice path is opt-in only, because it loads a model the user imported.
    public var processingSource: VoiceStudioProcessingSource {
        get {
            self.queue.sync {
                let raw = UserDefaults.standard.string(forKey: VoiceStudio.sourceKey)
                return raw.flatMap { VoiceStudioProcessingSource(rawValue: $0) } ?? .effect
            }
        }
        set {
            self.queue.sync { UserDefaults.standard.set(newValue.rawValue, forKey: VoiceStudio.sourceKey) }
        }
    }

    /// The imported `.onnx` model used by the `.character` source, if one was ever selected.
    /// Stored by identifier; a deleted import simply resolves to nil at processing time.
    public var selectedCharacterModelIdentifier: String? {
        get { self.queue.sync { UserDefaults.standard.string(forKey: VoiceStudio.characterModelKey) } }
        set {
            self.queue.sync {
                if let newValue = newValue {
                    UserDefaults.standard.set(newValue, forKey: VoiceStudio.characterModelKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: VoiceStudio.characterModelKey)
                }
            }
        }
    }

    // MARK: - The recording hook

    /// The one method the voice-recording pipeline calls.
    ///
    /// It takes the original bytes and the chat they belong to, and returns the bytes to send. The
    /// original is the result on every path except success, so the caller can hold it before
    /// calling and send the original if this ever returns the original — but it does not need to,
    /// because the contract guarantees a sendable file comes back regardless.
    public func processRecording(original: Data, forChat peerId: String?, mode: ProcessingMode = .studio) -> VoiceMessageProcessor.Result {
        guard self.isEnabled else {
            return VoiceMessageProcessor.Result(data: original, isOriginal: true, reason: nil, durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: false)
        }

        func originalResult(_ reason: VoiceMessageProcessor.ProcessingFailure?, _ statusText: String?) -> VoiceMessageProcessor.Result {
            return VoiceMessageProcessor.Result(data: original, isOriginal: true, reason: reason, statusText: statusText, durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: false)
        }

        switch self.processingSource {
        case .original:
            return originalResult(nil, nil)

        case .character:
            // No model selected (or it was deleted): say so and send the original. Falling back
            // to the effect silently would hide a configuration mistake the user can fix.
            guard let identifier = self.selectedCharacterModelIdentifier,
                  let descriptor = self.models.model(identifier: identifier),
                  let modelURL = self.models.storedURL(for: identifier) else {
                return originalResult(.processingFailed, "No character voice model is selected. Import one in Voice Studio settings; the original will be sent.")
            }
            let profile = self.profiles.resolve(forChat: peerId)
            var hubertURL: URL?
            var rmvpeURL: URL?
            if descriptor.format == .converted {
                // Converted voices run the three-stage pipeline and need the shared engine.
                guard let engine = VoiceEngineStore.readyFiles() else {
                    return originalResult(.processingFailed, "The voice engine is not downloaded yet. Download it in AI Models settings; the original will be sent.")
                }
                hubertURL = engine.hubertURL
                rmvpeURL = engine.rmvpeURL
            }
            let request = CharacterModelRequest(
                modelURL: modelURL,
                indexURL: self.models.indexStoredURL(for: identifier),
                pitchSemitones: profile?.effect.pitchSemitones ?? 0,
                hubertURL: hubertURL,
                rmvpeURL: rmvpeURL,
                modelSampleRate: descriptor.sampleRate > 0 ? descriptor.sampleRate : 48000,
                indexRate: 0.75
            )
            let input = VoiceMessageProcessor.Input(
                original: original,
                profile: profile,
                characterModel: request,
                mode: mode,
                lowPower: self.isLowPower
            )
            return self.processor.process(input)

        case .effect:
            guard let profile = self.profiles.resolve(forChat: peerId) else {
                return originalResult(nil, nil)
            }
            let input = VoiceMessageProcessor.Input(
                original: original,
                profile: profile,
                mode: mode,
                lowPower: self.isLowPower
            )
            return self.processor.process(input)
        }
    }

    /// Whether the hook would do anything for the given chat, without running it.
    public func canProcess(forChat peerId: String?) -> Bool {
        guard self.isEnabled else { return false }
        switch self.processingSource {
        case .original:
            return false
        case .character:
            guard let identifier = self.selectedCharacterModelIdentifier,
                  self.models.model(identifier: identifier) != nil else {
                return false
            }
            let input = VoiceMessageProcessor.Input(original: Data(), profile: self.profiles.resolve(forChat: peerId), characterModel: CharacterModelRequest(modelURL: URL(fileURLWithPath: "/dev/null"), indexURL: nil, pitchSemitones: 0), mode: .studio, lowPower: self.isLowPower)
            return self.processor.canProcess(input)
        case .effect:
            guard let profile = self.profiles.resolve(forChat: peerId) else { return false }
            let input = VoiceMessageProcessor.Input(original: Data(), profile: profile, mode: .studio, lowPower: self.isLowPower)
            return self.processor.canProcess(input)
        }
    }

    // MARK: - Convenience for the UI

    public func profilesList() -> [VoiceProfile] {
        return self.profiles.all()
    }

    public func usableModels() -> [ModelDescriptor] {
        return self.models.usableModels()
    }

    public func allModels() -> [ModelDescriptor] {
        return self.models.models()
    }

    public func totalModelBytes() -> Int64 {
        return self.models.totalBytes()
    }

    public func globalDefaultProfile() -> VoiceProfile? {
        return self.profiles.globalDefault()
    }
}
