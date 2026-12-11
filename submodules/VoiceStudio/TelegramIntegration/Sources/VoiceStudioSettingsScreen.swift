import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import AccountContext
import VoiceStudioAudioEngine
import VoiceStudioVoiceProfiles
import VoiceStudioProcessing

// MARK: - Sections

/// The three groups the screen is laid out in: the master switch and the mode, the profiles, and
/// everything that decides how a recording is processed. Each is one `.blocks` card in the list,
/// with a section header above it.
private enum VoiceStudioSection: Int32 {
    case general
    case voiceProfiles
    case processing
}

// MARK: - State

/// Everything on the screen that can change while it is open: the switch, the counts read back
/// from the stores, and the mode. It travels through a `ValuePromise`, so a store change publishes
/// a new value and the list re-renders — the entries are a pure function of this state, never of a
/// mutable field someone forgot to refresh.
private struct VoiceStudioSettingsState: Equatable {
    var enabled: Bool
    var profiles: [VoiceProfile]
    var modelCount: Int
    var totalModelBytes: Int64
    /// Number of effects this build actually ships, read from the factory rather than a literal:
    /// a hardcoded "10" would keep saying 10 after an effect is added or removed.
    var effectsCount: Int
    var currentMode: ProcessingMode
    var canRunRealtime: Bool

    init(studio: VoiceStudio) {
        self.enabled = studio.isEnabled
        self.profiles = studio.profilesList()
        self.modelCount = studio.usableModels().count
        self.totalModelBytes = studio.totalModelBytes()
        self.effectsCount = AudioEffectFactory.availableIdentifiers.count
        // REAL-TIME is offered only when the engine has verified it can run, which it has not, so
        // this stays false and the spec's "never show a mode as working until it is" holds.
        self.currentMode = .studio
        self.canRunRealtime = false
    }

    /// The profile processing would use for an unbound chat, if any — the checkmark the preset
    /// rows and the custom rows show.
    var globalDefault: VoiceProfile? {
        return self.profiles.first(where: { $0.isGlobalDefault })
    }

    /// The user's own voices: everything that is neither a built-in preset nor "no effect". Those
    /// two have rows of their own, so only the rest are listed as editable profiles.
    var customProfiles: [VoiceProfile] {
        let presetSpecs = AudioEffectFactory.Preset.allCases.map { $0.spec }
        return self.profiles.filter { profile in
            guard !profile.chain.effects.isEmpty else { return false }
            return !presetSpecs.contains(profile.chain)
        }
    }
}

// MARK: - Entries

private enum VoiceStudioEntry: ItemListNodeEntry {
    case generalHeader
    case enabled
    case mode
    case profilesHeader
    case preset(AudioEffectFactory.Preset)
    case noEffect
    case createCustomVoice
    case customProfile(index: Int, profile: VoiceProfile)
    case processingHeader
    case aiModels
    case audioEffects
    case processing
    case chatProfiles
    case performance
    case storage

    var section: ItemListSectionId {
        switch self {
        case .generalHeader, .enabled, .mode:
            return VoiceStudioSection.general.rawValue
        case .profilesHeader, .preset, .noEffect, .createCustomVoice, .customProfile:
            return VoiceStudioSection.voiceProfiles.rawValue
        case .processingHeader, .aiModels, .audioEffects, .processing, .chatProfiles, .performance, .storage:
            return VoiceStudioSection.processing.rawValue
        }
    }

    /// Unique and ascending in list order. The list is diffed by this value, so two rows sharing
    /// one (as the three headers used to, all at 0) merge into a single row that flickers between
    /// their contents. Presets are numbered in their own band, and the custom voices start above
    /// them so the section keeps its order as voices come and go.
    var stableId: Int64 {
        switch self {
        case .generalHeader: return 0
        case .enabled: return 1
        case .mode: return 2
        case .profilesHeader: return 10
        case .preset(let preset): return 100 + Int64(AudioEffectFactory.Preset.allCases.firstIndex(of: preset) ?? 0)
        case .noEffect: return 110
        case .createCustomVoice: return 111
        case .customProfile(let index, _): return 200 + Int64(index)
        case .processingHeader: return 10_000
        case .aiModels: return 10_010
        case .audioEffects: return 10_020
        case .processing: return 10_030
        case .chatProfiles: return 10_040
        case .performance: return 10_050
        case .storage: return 10_060
        }
    }

    static func <(lhs: VoiceStudioEntry, rhs: VoiceStudioEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! VoiceStudioSettingsArguments
        switch self {
        case .generalHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "GENERAL", sectionId: self.section)
        case .profilesHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "VOICE PROFILES", sectionId: self.section)
        case .processingHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "PROCESSING", sectionId: self.section)

        case .enabled:
            return ItemListSwitchItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: arguments.strings.voiceStudioEnabled,
                value: arguments.state.enabled,
                sectionId: self.section,
                style: .blocks,
                updated: { [weak arguments] value in
                    arguments?.toggleEnabled(value)
                }
            )

        case .mode:
            let label: String
            switch arguments.state.currentMode {
            case .studio: label = arguments.strings.modeStudio
            case .quick: label = arguments.strings.modeQuick
            case .realtime: label = arguments.strings.modeRealtime
            }
            // REAL-TIME is disclosed only when the engine has verified it can run, which is what the
            // spec requires: a mode is never shown as working until it is.
            return ItemListDisclosureItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: arguments.strings.mode,
                label: arguments.state.canRunRealtime ? label : arguments.strings.modeAvailable,
                sectionId: self.section,
                style: .blocks,
                disclosureStyle: .none,
                action: nil
            )

        case .preset(let preset):
            let isActive = arguments.state.globalDefault?.chain == preset.spec
            return ItemListCheckboxItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: preset.displayName,
                style: .right,
                checked: isActive,
                zeroSeparatorInsets: false,
                sectionId: self.section,
                action: { [weak arguments] in
                    arguments?.selectPreset(preset)
                }
            )

        case .noEffect:
            let isActive = arguments.state.globalDefault?.chain.effects.isEmpty == true
            return ItemListCheckboxItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: "No effect",
                style: .right,
                checked: isActive,
                zeroSeparatorInsets: false,
                sectionId: self.section,
                action: { [weak arguments] in
                    arguments?.selectNoEffect()
                }
            )

        case .createCustomVoice:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: "Create your own voice", label: "",
                sectionId: self.section, style: .blocks,
                action: { [weak arguments] in arguments?.createCustomVoice() }
            )

        case .customProfile(_, let profile):
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: profile.name, label: profile.isGlobalDefault ? "Default" : "",
                sectionId: self.section, style: .blocks,
                action: { [weak arguments] in arguments?.editProfile(profile) }
            )
        case .aiModels:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.aiModels, label: "\(arguments.state.modelCount)",
                sectionId: self.section, style: .blocks,
                action: { [weak arguments] in arguments?.openModels() }
            )
        case .audioEffects:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.audioEffects, label: "\(arguments.state.effectsCount)",
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: nil
            )
        case .processing:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.processing, label: arguments.strings.processingInfo,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: nil
            )
        case .chatProfiles:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.chatProfiles, label: arguments.strings.chatProfilesInfo,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.updateState() }
            )
        case .performance:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.performance, label: arguments.strings.performanceInfo,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: nil
            )
        case .storage:
            let storageLabel = String(format: "%.1f MB", Double(arguments.state.totalModelBytes) / 1_000_000.0)
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.storage, label: storageLabel,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.updateState() }
            )
        }
    }
}

// MARK: - Strings

/// Localized strings for the screen. The source of truth is `Localizable.strings`; until the
/// `Settings.VoiceStudio.*` keys are added to the translation project these fall back to the
/// developer-facing names, which is the same fallback `AudioEffect.displayName` already uses.
struct VoiceStudioSettingsStrings {
    let voiceStudioEnabled: String
    let mode: String
    let modeAvailable: String
    let modeStudio: String
    let modeQuick: String
    let modeRealtime: String
    let voiceProfiles: String
    let voiceLibrary: String
    let aiModels: String
    let audioEffects: String
    let audioEffectsCount: String
    let processing: String
    let processingInfo: String
    let chatProfiles: String
    let chatProfilesInfo: String
    let performance: String
    let performanceInfo: String
    let storage: String
    let noProfiles: String

    static let `default` = VoiceStudioSettingsStrings(
        voiceStudioEnabled: "Voice Studio",
        mode: "Mode",
        modeAvailable: "Studio",
        modeStudio: "Studio",
        modeQuick: "Quick",
        modeRealtime: "Real-Time",
        voiceProfiles: "Voice Profiles",
        voiceLibrary: "Voice Library",
        aiModels: "AI Models",
        audioEffects: "Audio Effects",
        audioEffectsCount: "10",
        processing: "Processing",
        processingInfo: "Local",
        chatProfiles: "Chat Profiles",
        chatProfilesInfo: "Per chat",
        performance: "Performance",
        performanceInfo: "On device",
        storage: "Storage",
        noProfiles: "No profiles yet"
    )
}

// MARK: - Arguments

private final class VoiceStudioSettingsArguments {
    let context: AccountContext
    let strings: VoiceStudioSettingsStrings
    /// The current screen state. Written when the promise publishes (and by `updateState` before it
    /// publishes), read by `item(...)`, which receives nothing else.
    var state: VoiceStudioSettingsState
    let statePromise: ValuePromise<VoiceStudioSettingsState>

    init(context: AccountContext) {
        self.context = context
        self.strings = VoiceStudioSettingsStrings.default
        let state = VoiceStudioSettingsState(studio: VoiceStudio.shared)
        self.state = state
        self.statePromise = ValuePromise<VoiceStudioSettingsState>(state, ignoreRepeated: true)
    }

    /// Re-read the stores and publish the result. Every action on the screen ends here, so the
    /// counts and the storage figure the list shows are always the stores' own, and the switch is
    /// always the flag the recording hook reads.
    func updateState() {
        let updated = VoiceStudioSettingsState(studio: VoiceStudio.shared)
        guard updated != self.state else { return }
        self.state = updated
        self.statePromise.set(updated)
    }

    func toggleEnabled(_ value: Bool) {
        VoiceStudio.shared.isEnabled = value
        self.updateState()
    }

    /// Set by the factory: push the voice editor. A nil profile creates a new voice.
    var presentEditor: ((VoiceProfile?) -> Void)?
    /// Set by the factory: push the AI models screen (import, licence, delete).
    var presentModels: (() -> Void)?

    /// A preset row: make the preset's profile the one processing uses. Tapping a preset either
    /// reuses the profile that already holds this chain or creates it, and saving it as the global
    /// default clears the previous one — the store's own single-default rule, not a second copy of
    /// it here.
    func selectPreset(_ preset: AudioEffectFactory.Preset) {
        self.selectChain(preset.spec, name: preset.displayName)
    }

    func selectNoEffect() {
        self.selectChain(AudioEffectFactory.ChainSpec(effects: []), name: "No effect")
    }

    private func selectChain(_ chain: AudioEffectFactory.ChainSpec, name: String) {
        let studio = VoiceStudio.shared
        var profile = studio.profilesList().first(where: { $0.chain == chain }) ?? VoiceProfile(name: name, chain: chain)
        profile.isGlobalDefault = true
        _ = try? studio.profiles.save(profile)
        self.updateState()
    }

    func createCustomVoice() {
        self.presentEditor?(nil)
    }

    func editProfile(_ profile: VoiceProfile) {
        self.presentEditor?(profile)
    }

    func openModels() {
        self.presentModels?()
    }
}

// MARK: - Screen

extension VoiceStudio {
    /// The settings screen the Settings entry opens. A real `ItemListController`, not a stub: the
    /// list is `presentationData` combined with the state promise, so flipping the master switch
    /// republishes the state and the row re-renders from the very flag the recording hook reads.
    public func makeSettingsScreen(context: AccountContext) -> ViewController {
        let arguments = VoiceStudioSettingsArguments(context: context)

        let signal = combineLatest(context.sharedContext.presentationData, arguments.statePromise.get())
        |> deliverOnMainQueue
        |> map { presentationData, state -> (ItemListControllerState, (ItemListNodeState, Any)) in
            arguments.state = state
            let controllerState = ItemListControllerState(
                presentationData: ItemListPresentationData(presentationData),
                title: .text(presentationData.strings.Settings_VoiceStudio),
                leftNavigationButton: nil,
                rightNavigationButton: nil,
                backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
            )
            let listState = ItemListNodeState(
                presentationData: ItemListPresentationData(presentationData),
                entries: self.voiceStudioEntries(state: state),
                style: .blocks
            )
            return (controllerState, (listState, arguments))
        }

        let controller = ItemListController(context: context, state: signal)
        arguments.presentEditor = { [weak controller, weak arguments] profile in
            let editor = self.makeVoiceEditorScreen(context: context, existing: profile, onChanged: { [weak arguments] in
                arguments?.updateState()
            })
            (controller?.navigationController as? NavigationController)?.pushViewController(editor)
        }
        arguments.presentModels = { [weak controller, weak arguments] in
            let models = self.makeModelsScreen(context: context, onChanged: { [weak arguments] in
                arguments?.updateState()
            })
            (controller?.navigationController as? NavigationController)?.pushViewController(models)
        }
        return controller
    }

    private func voiceStudioEntries(state: VoiceStudioSettingsState) -> [VoiceStudioEntry] {
        var entries: [VoiceStudioEntry] = []
        entries.append(.generalHeader)
        entries.append(.enabled)
        entries.append(.mode)

        entries.append(.profilesHeader)
        for preset in AudioEffectFactory.Preset.allCases {
            entries.append(.preset(preset))
        }
        entries.append(.noEffect)
        entries.append(.createCustomVoice)
        for (index, profile) in state.customProfiles.enumerated() {
            entries.append(.customProfile(index: index, profile: profile))
        }

        entries.append(.processingHeader)
        entries.append(.aiModels)
        entries.append(.audioEffects)
        entries.append(.processing)
        entries.append(.chatProfiles)
        entries.append(.performance)
        entries.append(.storage)
        return entries
    }
}
