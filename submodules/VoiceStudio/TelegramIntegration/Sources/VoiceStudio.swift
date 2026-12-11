import Foundation
import SwiftSignalKit
import VoiceStudioAudioEngine
import VoiceStudioAudioIO
import VoiceStudioCoreMLRuntime
import VoiceStudioModelManager
import VoiceStudioVoiceProfiles
import VoiceStudioProcessing

/// The single object the rest of Telegram talks to.
///
/// It owns the three stores (profiles, models, the engine) and exposes them through one interface,
/// so the settings screen, the recording hook and the chat panel never reach into a module directly.
/// That is what keeps the integration a thin seam: if the internal design changes, only this file
/// changes, not a dozen call sites scattered through `TelegramUI` and `TelegramCore`.
public final class VoiceStudio: @unchecked Sendable {
    public let profiles: VoiceProfileStore
    public let models: ModelManager
    public let runtime: CoreMLRuntime
    private let processor: VoiceMessageProcessor

    private let queue = DispatchQueue(label: "VoiceStudio.Coordinator")
    private var lowPower: Bool = false

    /// The single global instance. There is one coordinator because the device has one Neural
    /// Engine and because processing must not run two heavy jobs at once.
    public static let shared = VoiceStudio()

    /// `UserDefaults` key for the master switch. The standard suite, not a shared one: a
    /// sideloaded install has no app group, and this flag only ever needs to be read by the app
    /// itself.
    private static let enabledKey = "voiceStudio.isEnabled"

    public init(
        profiles: VoiceProfileStore = VoiceProfileStore(),
        models: ModelManager = ModelManager(),
        runtime: CoreMLRuntime = CoreMLRuntime()
    ) {
        self.profiles = profiles
        self.models = models
        self.runtime = runtime
        let configuration = AudioEngine.Configuration()
        self.processor = VoiceMessageProcessor(configuration: configuration, runtime: runtime)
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

    // MARK: - The recording hook

    /// The one method the voice-recording pipeline calls.
    ///
    /// It takes the original bytes and the chat they belong to, and returns the bytes to send. The
    /// original is the result on every path except success, so the caller can hold it before
    /// calling and send the original if this ever returns the original — but it does not need to,
    /// because the contract guarantees a sendable file comes back regardless.
    public func processRecording(original: Data, forChat peerId: String?, mode: ProcessingMode = .studio) -> VoiceMessageProcessor.Result {
        // Off, or low power and no usable DSP chain: send the original without any work.
        guard self.isEnabled else {
            return VoiceMessageProcessor.Result(data: original, isOriginal: true, reason: nil, durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: false)
        }

        guard let profile = self.profiles.resolve(forChat: peerId) else {
            return VoiceMessageProcessor.Result(data: original, isOriginal: true, reason: nil, durationMilliseconds: 0, peakMemoryBytes: 0, usedModel: false)
        }

        let loadedModel = profile.modelIdentifier.flatMap { self.models.loadModelNow(identifier: $0) }

        let input = VoiceMessageProcessor.Input(
            original: original,
            profile: profile,
            model: loadedModel,
            mode: mode,
            lowPower: self.isLowPower
        )

        return self.processor.process(input)
    }

    /// Whether the hook would do anything for the given chat, without running it.
    public func canProcess(forChat peerId: String?) -> Bool {
        guard self.isEnabled else { return false }
        guard let profile = self.profiles.resolve(forChat: peerId) else { return false }
        let input = VoiceMessageProcessor.Input(original: Data(), profile: profile, mode: .studio, lowPower: self.isLowPower)
        return self.processor.canProcess(input)
    }

    // MARK: - Convenience for the UI

    public func profilesList() -> [VoiceProfile] {
        return self.profiles.all()
    }

    public func usableModels() -> [ModelDescriptor] {
        return self.models.usableModels()
    }

    public func totalModelBytes() -> Int64 {
        return self.models.totalBytes()
    }

    public func globalDefaultProfile() -> VoiceProfile? {
        return self.profiles.globalDefault()
    }
}
