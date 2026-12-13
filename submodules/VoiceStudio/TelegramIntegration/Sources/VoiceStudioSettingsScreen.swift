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

/// The three groups the screen is laid out in: the master switch and the mode, the voices, and
/// everything else. Each is one `.blocks` card in the list, with a section header above it.
private enum VoiceStudioSection: Int32 {
    case general
    case voiceProfiles
    case processing
}

// MARK: - State

/// Everything on the screen that can change while it is open: the switch, the profiles, the model
/// counts, and the mode. It travels through a `ValuePromise`, so a store change publishes a new
/// value and the list re-renders — the entries are a pure function of this state.
private struct VoiceStudioSettingsState: Equatable {
    var enabled: Bool
    var profiles: [VoiceProfile]
    var modelCount: Int
    var hasBasicHubert: Bool
    var totalModelBytes: Int64
    var processingSource: VoiceStudioProcessingSource
    var selectedCharacterModelName: String?

    init(studio: VoiceStudio) {
        self.enabled = studio.isEnabled
        self.profiles = studio.profilesList()
        self.modelCount = studio.usableModels().count
        self.hasBasicHubert = studio.models.basicModelDescriptor(for: .hubert) != nil
        self.totalModelBytes = studio.totalModelBytes()
        self.processingSource = studio.processingSource
        self.selectedCharacterModelName = studio.selectedCharacterModelIdentifier.flatMap { studio.models.model(identifier: $0)?.displayName }
    }

    /// The profile processing would use for an unbound chat, if any — the checkmark the preset
    /// rows and the custom rows show.
    var globalDefault: VoiceProfile? {
        return self.profiles.first(where: { $0.isGlobalDefault })
    }

    /// The user's own voices: everything that is neither a built-in preset nor identity. Those
    /// have rows of their own, so only the rest are listed as editable profiles.
    var customProfiles: [VoiceProfile] {
        let presetSettings = VoiceEffectPreset.allCases.map { $0.settings }
        return self.profiles.filter { profile in
            guard !profile.effect.isIdentity else { return false }
            return !presetSettings.contains(profile.effect)
        }
    }
}

// MARK: - Entries

private enum VoiceStudioEntry: ItemListNodeEntry {
    case generalHeader
    case enabled
    case source(VoiceStudioProcessingSource)
    case profilesHeader
    case preset(VoiceEffectPreset)
    case noEffect
    case createCustomVoice
    case customProfile(index: Int, profile: VoiceProfile)
    case processingHeader
    case aiModels
    case basicModels
    case audioEffects
    case processing
    case chatProfiles
    case performance
    case storage

    var section: ItemListSectionId {
        switch self {
        case .generalHeader, .enabled, .source:
            return VoiceStudioSection.general.rawValue
        case .profilesHeader, .preset, .noEffect, .createCustomVoice, .customProfile:
            return VoiceStudioSection.voiceProfiles.rawValue
        case .processingHeader, .aiModels, .basicModels, .audioEffects, .processing, .chatProfiles, .performance, .storage:
            return VoiceStudioSection.processing.rawValue
        }
    }

    /// Unique and ascending in list order: the list is diffed by this value, so shared ids would
    /// merge distinct rows into one another.
    var stableId: Int64 {
        switch self {
        case .generalHeader: return 0
        case .enabled: return 1
        case .source(let source): return 2 + Int64(VoiceStudioProcessingSource.allCases.firstIndex(of: source) ?? 0)
        case .profilesHeader: return 10
        case .preset(let preset): return 100 + Int64(VoiceEffectPreset.allCases.firstIndex(of: preset) ?? 0)
        case .noEffect: return 110
        case .createCustomVoice: return 111
        case .customProfile(let index, _): return 200 + Int64(index)
        case .processingHeader: return 10_000
        case .aiModels: return 10_010
        case .basicModels: return 10_011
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
                title: "Voice Studio",
                value: arguments.state.enabled,
                sectionId: self.section,
                style: .blocks,
                updated: { [weak arguments] value in
                    arguments?.toggleEnabled(value)
                }
            )

        case .source(let source):
            let subtitle: String?
            switch source {
            case .effect:
                subtitle = "Pitch, formant and volume"
            case .character:
                subtitle = arguments.state.selectedCharacterModelName ?? "No model selected — import one below"
            case .original:
                subtitle = nil
            }
            return ItemListCheckboxItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: source.displayName,
                subtitle: subtitle,
                style: .right,
                checked: arguments.state.processingSource == source,
                zeroSeparatorInsets: false,
                sectionId: self.section,
                action: { [weak arguments] in
                    arguments?.selectSource(source)
                }
            )

        case .preset(let preset):
            let isActive = arguments.state.globalDefault?.effect == preset.settings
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
            let isActive = arguments.state.globalDefault?.effect.isIdentity == true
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
                title: "AI Models", label: "\(arguments.state.modelCount)",
                sectionId: self.section, style: .blocks,
                action: { [weak arguments] in arguments?.openModels() }
            )
        case .basicModels:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: "Basic Models", label: arguments.state.hasBasicHubert ? "HuBERT" : "—",
                sectionId: self.section, style: .blocks,
                action: { [weak arguments] in arguments?.openBasicModels() }
            )
        case .audioEffects:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: "Audio Effects", label: "\(VoiceEffectSettings.controlCount)",
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: nil
            )
        case .processing:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: "Processing", label: "Local",
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: nil
            )
        case .chatProfiles:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: "Chat Profiles", label: "Per chat",
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.updateState() }
            )
        case .performance:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: "Performance", label: "On device",
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: nil
            )
        case .storage:
            let storageLabel = String(format: "%.1f MB", Double(arguments.state.totalModelBytes) / 1_000_000.0)
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: "Storage", label: storageLabel,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.updateState() }
            )
        }
    }
}

// MARK: - Arguments

private final class VoiceStudioSettingsArguments {
    let context: AccountContext
    /// The current screen state. Written when the promise publishes (and by `updateState` before it
    /// publishes), read by `item(...)`, which receives nothing else.
    var state: VoiceStudioSettingsState
    let statePromise: ValuePromise<VoiceStudioSettingsState>

    init(context: AccountContext) {
        self.context = context
        let state = VoiceStudioSettingsState(studio: VoiceStudio.shared)
        self.state = state
        self.statePromise = ValuePromise<VoiceStudioSettingsState>(state, ignoreRepeated: true)
    }

    /// Re-read the stores and publish the result. Every action on the screen ends here, so the
    /// counts and the storage figure the list shows are always the stores' own.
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

    func selectSource(_ source: VoiceStudioProcessingSource) {
        VoiceStudio.shared.processingSource = source
        self.updateState()
    }

    /// Set by the factory: push the voice editor. A nil profile creates a new voice.
    var presentEditor: ((VoiceProfile?) -> Void)?
    /// Set by the factory: push the AI models screen (import, delete).
    var presentModels: (() -> Void)?
    /// Set by the factory: push the basic models screen (shared HuBERT).
    var presentBasicModels: (() -> Void)?

    /// A preset row: reuse the profile that already holds these settings or create it, and save
    /// it as the global default — the store's own single-default rule does the rest.
    func selectPreset(_ preset: VoiceEffectPreset) {
        self.selectEffect(preset.settings, name: preset.displayName)
    }

    func selectNoEffect() {
        self.selectEffect(.identity, name: "No effect")
    }

    private func selectEffect(_ effect: VoiceEffectSettings, name: String) {
        let studio = VoiceStudio.shared
        var profile = studio.profilesList().first(where: { $0.effect == effect }) ?? VoiceProfile(name: name, effect: effect)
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

    func openBasicModels() {
        self.presentBasicModels?()
    }
}

// MARK: - Screen

extension VoiceStudio {
    /// The settings screen the Settings entry opens. The list is `presentationData` combined with
    /// the state promise, so flipping the master switch republishes the state and the row
    /// re-renders from the very flag the recording hook reads.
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
        arguments.presentBasicModels = { [weak controller, weak arguments] in
            let basicModels = self.makeBasicModelsScreen(context: context, onChanged: { [weak arguments] in
                arguments?.updateState()
            })
            (controller?.navigationController as? NavigationController)?.pushViewController(basicModels)
        }
        return controller
    }

    private func voiceStudioEntries(state: VoiceStudioSettingsState) -> [VoiceStudioEntry] {
        var entries: [VoiceStudioEntry] = []
        entries.append(.generalHeader)
        entries.append(.enabled)
        for source in VoiceStudioProcessingSource.allCases {
            entries.append(.source(source))
        }

        entries.append(.profilesHeader)
        for preset in VoiceEffectPreset.allCases {
            entries.append(.preset(preset))
        }
        entries.append(.noEffect)
        entries.append(.createCustomVoice)
        for (index, profile) in state.customProfiles.enumerated() {
            entries.append(.customProfile(index: index, profile: profile))
        }

        entries.append(.processingHeader)
        entries.append(.aiModels)
        entries.append(.basicModels)
        entries.append(.audioEffects)
        entries.append(.processing)
        entries.append(.chatProfiles)
        entries.append(.performance)
        entries.append(.storage)
        return entries
    }
}
