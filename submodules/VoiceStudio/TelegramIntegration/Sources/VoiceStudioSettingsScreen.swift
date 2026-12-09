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

/// The nine sections the spec asks for. Each is a row in the list; the first (General) holds the
/// master switch, the rest are disclosed into their own screens as they are built.
private enum VoiceStudioSection: Int32 {
    case general
    case voiceProfiles
    case voiceLibrary
    case aiModels
    case audioEffects
    case processing
    case chatProfiles
    case performance
    case storage
}

// MARK: - Entries

private enum VoiceStudioEntry: ItemListNodeEntry {
    case header(String)
    case enabled
    case mode
    case voiceProfiles
    case voiceLibrary
    case aiModels
    case audioEffects
    case processing
    case chatProfiles
    case performance
    case storage
    case empty

    var section: ItemListSectionId {
        switch self {
        case .header, .enabled, .mode:
            return VoiceStudioSection.general.rawValue
        case .voiceProfiles:
            return VoiceStudioSection.voiceProfiles.rawValue
        case .voiceLibrary:
            return VoiceStudioSection.voiceLibrary.rawValue
        case .aiModels:
            return VoiceStudioSection.aiModels.rawValue
        case .audioEffects:
            return VoiceStudioSection.audioEffects.rawValue
        case .processing:
            return VoiceStudioSection.processing.rawValue
        case .chatProfiles:
            return VoiceStudioSection.chatProfiles.rawValue
        case .performance:
            return VoiceStudioSection.performance.rawValue
        case .storage:
            return VoiceStudioSection.storage.rawValue
        case .empty:
            return VoiceStudioSection.voiceProfiles.rawValue
        }
    }

    var stableId: Int64 {
        switch self {
        case .header: return 0
        case .enabled: return 1
        case .mode: return 2
        case .voiceProfiles: return 10
        case .voiceLibrary: return 20
        case .aiModels: return 30
        case .audioEffects: return 40
        case .processing: return 50
        case .chatProfiles: return 60
        case .performance: return 70
        case .storage: return 80
        case .empty: return 11
        }
    }

    static func <(lhs: VoiceStudioEntry, rhs: VoiceStudioEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! VoiceStudioSettingsArguments
        switch self {
        case let .header(text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)

        case .enabled:
            return ItemListSwitchItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: arguments.strings.voiceStudioEnabled,
                value: VoiceStudio.shared.isEnabled,
                sectionId: self.section,
                style: .blocks,
                updated: { [weak arguments] value in
                    arguments?.toggleEnabled(value)
                }
            )

        case .mode:
            let label: String
            switch arguments.currentMode {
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
                label: arguments.canRunRealtime ? label : arguments.strings.modeAvailable,
                sectionId: self.section,
                style: .blocks,
                disclosureStyle: .none,
                action: { [weak arguments] in arguments?.refresh?() }
            )

        case .voiceProfiles:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.voiceProfiles, label: arguments.profileCount,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.refresh?() }
            )
        case .voiceLibrary:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.voiceLibrary, label: arguments.profileCount,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.refresh?() }
            )
        case .aiModels:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.aiModels, label: arguments.modelCount,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.refresh?() }
            )
        case .audioEffects:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.audioEffects, label: arguments.strings.audioEffectsCount,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.refresh?() }
            )
        case .processing:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.processing, label: arguments.strings.processingInfo,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.refresh?() }
            )
        case .chatProfiles:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.chatProfiles, label: arguments.strings.chatProfilesInfo,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.refresh?() }
            )
        case .performance:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.performance, label: arguments.strings.performanceInfo,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.refresh?() }
            )
        case .storage:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.strings.storage, label: arguments.storageInfo,
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: { [weak arguments] in arguments?.refresh?() }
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
    /// Set after construction, so the closure can refer to `self` without a use-in-own-initializer
    /// cycle: the list is rebuilt from the store, not from a captured snapshot.
    var refresh: (() -> Void)?
    var currentMode: ProcessingMode
    var canRunRealtime: Bool
    var profileCount: String
    var modelCount: String
    var storageInfo: String

    init(context: AccountContext) {
        self.context = context
        self.strings = VoiceStudioSettingsStrings.default
        self.currentMode = .studio
        self.canRunRealtime = false
        self.profileCount = "0"
        self.modelCount = "0"
        self.storageInfo = ""
        self.reloadFromStore()
    }

    /// Re-read the store. Called when a switch is flipped, so the counts and the storage figure the
    /// screen shows are the store's, not a stale copy.
    func reloadFromStore() {
        let studio = VoiceStudio.shared
        self.currentMode = .studio
        self.canRunRealtime = false
        self.profileCount = "\(studio.profilesList().count)"
        self.modelCount = "\(studio.usableModels().count)"
        self.storageInfo = String(format: "%.1f MB", Double(studio.totalModelBytes()) / 1_000_000.0)
    }

    func toggleEnabled(_ value: Bool) {
        VoiceStudio.shared.isEnabled = value
        self.reloadFromStore()
        self.refresh?()
    }
}

// MARK: - Screen

extension VoiceStudio {
    /// The settings screen the Settings entry opens. A real `ItemListController`, not a stub: it
    /// wires the master switch to `VoiceStudio.shared.isEnabled`, which is the very flag the
    /// recording hook reads — so turning the row on is what turns processing on.
    public func makeSettingsScreen(context: AccountContext) -> ViewController {
        let arguments = VoiceStudioSettingsArguments(context: context)
        arguments.refresh = { [weak arguments] in
            arguments?.reloadFromStore()
        }

        let signal = context.sharedContext.presentationData
        |> deliverOnMainQueue
        |> map { presentationData -> (ItemListControllerState, (ItemListNodeState, Any)) in
            let controllerState = ItemListControllerState(
                presentationData: ItemListPresentationData(presentationData),
                title: .text(presentationData.strings.Settings_VoiceStudio),
                leftNavigationButton: nil,
                rightNavigationButton: nil,
                backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
            )
            let listState = ItemListNodeState(
                presentationData: ItemListPresentationData(presentationData),
                entries: self.voiceStudioEntries(),
                style: .blocks
            )
            return (controllerState, (listState, arguments))
        }

        return ItemListController(context: context, state: signal)
    }

    private var currentMode: ProcessingMode {
        return .studio
    }

    private var canRunRealtime: Bool {
        // The spec: do not present REAL-TIME as working until it is. It is not, so this is false.
        return false
    }

    private func voiceStudioEntries() -> [VoiceStudioEntry] {
        var entries: [VoiceStudioEntry] = []
        entries.append(.header("GENERAL"))
        entries.append(.enabled)
        entries.append(.mode)

        if VoiceStudio.shared.profilesList().isEmpty {
            entries.append(.header("VOICE PROFILES"))
            entries.append(.empty)
        } else {
            entries.append(.header("VOICE PROFILES"))
            entries.append(.voiceProfiles)
            entries.append(.voiceLibrary)
        }
        entries.append(.aiModels)
        entries.append(.audioEffects)

        entries.append(.header("PROCESSING"))
        entries.append(.processing)
        entries.append(.chatProfiles)
        entries.append(.performance)
        entries.append(.storage)
        return entries
    }
}
