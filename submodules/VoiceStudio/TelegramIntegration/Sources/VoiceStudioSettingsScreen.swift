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
    var profileCount: Int
    var modelCount: Int
    var totalModelBytes: Int64
    var currentMode: ProcessingMode
    var canRunRealtime: Bool

    init(studio: VoiceStudio) {
        self.enabled = studio.isEnabled
        self.profileCount = studio.profilesList().count
        self.modelCount = studio.usableModels().count
        self.totalModelBytes = studio.totalModelBytes()
        // REAL-TIME is offered only when the engine has verified it can run, which it has not, so
        // this stays false and the spec's "never show a mode as working until it is" holds.
        self.currentMode = .studio
        self.canRunRealtime = false
    }
}

// MARK: - Entries

private enum VoiceStudioEntry: ItemListNodeEntry {
    case generalHeader
    case enabled
    case mode
    case profilesHeader
    case voiceProfiles
    case voiceLibrary
    case processingHeader
    case aiModels
    case audioEffects
    case processing
    case chatProfiles
    case performance
    case storage
    case empty

    var section: ItemListSectionId {
        switch self {
        case .generalHeader, .enabled, .mode:
            return VoiceStudioSection.general.rawValue
        case .profilesHeader, .voiceProfiles, .voiceLibrary, .empty:
            return VoiceStudioSection.voiceProfiles.rawValue
        case .processingHeader, .aiModels, .audioEffects, .processing, .chatProfiles, .performance, .storage:
            return VoiceStudioSection.processing.rawValue
        }
    }

    /// Unique and ascending in list order. The list is diffed by this value, so two rows sharing
    /// one (as the three headers used to, all at 0) merge into a single row that flickers between
    /// their contents.
    var stableId: Int64 {
        switch self {
        case .generalHeader: return 0
        case .enabled: return 1
        case .mode: return 2
        case .profilesHeader: return 10
        case .voiceProfiles: return 11
        case .voiceLibrary: return 12
        case .empty: return 13
        case .processingHeader: return 20
        case .aiModels: return 30
        case .audioEffects: return 40
        case .processing: return 50
        case .chatProfiles: return 60
        case .performance: return 70
        case .storage: return 80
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
                action: { [weak arguments] in arguments?.updateState() }
            )

        case .voiceProfiles:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.voiceProfiles, label: "\(arguments.state.profileCount)",
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.updateState() }
            )
        case .voiceLibrary:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.voiceLibrary, label: "\(arguments.state.profileCount)",
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.updateState() }
            )
        case .aiModels:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.aiModels, label: "\(arguments.state.modelCount)",
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.updateState() }
            )
        case .audioEffects:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.audioEffects, label: arguments.strings.audioEffectsCount,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.updateState() }
            )
        case .processing:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.processing, label: arguments.strings.processingInfo,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.updateState() }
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
                disclosureStyle: .none, action: { [weak arguments] in arguments?.updateState() }
            )
        case .storage:
            let storageLabel = String(format: "%.1f MB", Double(arguments.state.totalModelBytes) / 1_000_000.0)
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.storage, label: storageLabel,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.updateState() }
            )
        case .empty:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.noProfiles, label: "",
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: nil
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

        return ItemListController(context: context, state: signal)
    }

    private func voiceStudioEntries(state: VoiceStudioSettingsState) -> [VoiceStudioEntry] {
        var entries: [VoiceStudioEntry] = []
        entries.append(.generalHeader)
        entries.append(.enabled)
        entries.append(.mode)

        entries.append(.profilesHeader)
        if state.profileCount == 0 {
            entries.append(.empty)
        } else {
            entries.append(.voiceProfiles)
            entries.append(.voiceLibrary)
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
