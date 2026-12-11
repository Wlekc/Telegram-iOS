import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramPresentationData
import ItemListUI
import AccountContext
import VoiceStudioAudioEngine
import VoiceStudioVoiceProfiles

// MARK: - State

/// What the editor edits: the name, the preset the voice is built from, the three numbers that
/// make it the user's own (pitch in semitones, formant ratio, volume in decibels), and whether
/// saving it makes it the active voice. A nil `profileId` means a new voice is being created.
private struct VoiceStudioVoiceEditorState: Equatable {
    var profileId: String?
    var name: String
    var preset: VoiceEffectPreset
    var pitchText: String
    var formantText: String
    var volumeText: String
    var useByDefault: Bool

    init(existing: VoiceProfile?) {
        if let existing = existing {
            self.profileId = existing.id
            self.name = existing.name
            let effect = existing.effect
            self.preset = VoiceEffectPreset.matching(effect) ?? .natural
            self.pitchText = Self.text(effect.pitchSemitones)
            self.formantText = Self.text(effect.formantRatio)
            self.volumeText = Self.text(effect.volumeDb)
            self.useByDefault = existing.isGlobalDefault
        } else {
            self.profileId = nil
            self.name = ""
            self.preset = .natural
            self.pitchText = "0"
            self.formantText = "1"
            self.volumeText = "0"
            // A voice the user just created is the one they want to hear, so it starts active and
            // can be switched off on this very screen.
            self.useByDefault = true
        }
    }

    /// Short decimal text: integers without a fractional part, everything else to two places.
    static func text(_ value: Float) -> String {
        if value == value.rounded() {
            return String(Int(value))
        }
        return String(format: "%.2f", value)
    }
}

// MARK: - Entries

private enum VoiceStudioVoiceEditorEntry: ItemListNodeEntry {
    case nameInput
    case presetHeader
    case preset(VoiceEffectPreset)
    case pitchInput
    case formantInput
    case volumeInput
    case useByDefault
    case deleteVoice

    var section: ItemListSectionId {
        switch self {
        case .nameInput, .presetHeader, .preset, .pitchInput, .formantInput, .volumeInput, .useByDefault:
            return 0
        case .deleteVoice:
            // Its own section, so the destructive row sits apart from the fields.
            return 1
        }
    }

    var stableId: Int64 {
        switch self {
        case .nameInput: return 0
        case .presetHeader: return 10
        case .preset(let preset): return 20 + Int64(VoiceEffectPreset.allCases.firstIndex(of: preset) ?? 0)
        case .pitchInput: return 30
        case .formantInput: return 31
        case .volumeInput: return 32
        case .useByDefault: return 40
        case .deleteVoice: return 50
        }
    }

    static func <(lhs: VoiceStudioVoiceEditorEntry, rhs: VoiceStudioVoiceEditorEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! VoiceStudioVoiceEditorArguments
        let theme = presentationData.theme
        switch self {
        case .nameInput:
            return ItemListSingleLineInputItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: NSAttributedString(string: "Name", textColor: theme.list.itemPrimaryTextColor),
                text: arguments.state.name,
                placeholder: "Voice name",
                type: .regular(capitalization: false, autocorrection: false),
                maxLength: 64,
                sectionId: self.section,
                textUpdated: { [weak arguments] value in
                    arguments?.updateName(value)
                },
                action: {}
            )

        case .presetHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "PRESET", sectionId: self.section)

        case .preset(let preset):
            return ItemListCheckboxItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: preset.displayName,
                style: .right,
                checked: arguments.state.preset == preset,
                zeroSeparatorInsets: false,
                sectionId: self.section,
                action: { [weak arguments] in
                    arguments?.selectPreset(preset)
                }
            )

        case .pitchInput:
            return ItemListSingleLineInputItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: NSAttributedString(string: "Pitch (semitones)", textColor: theme.list.itemPrimaryTextColor),
                text: arguments.state.pitchText,
                placeholder: "0",
                type: .decimal,
                sectionId: self.section,
                textUpdated: { [weak arguments] value in
                    arguments?.updatePitch(value)
                },
                action: {}
            )

        case .formantInput:
            return ItemListSingleLineInputItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: NSAttributedString(string: "Formant", textColor: theme.list.itemPrimaryTextColor),
                text: arguments.state.formantText,
                placeholder: "1.00",
                type: .decimal,
                sectionId: self.section,
                textUpdated: { [weak arguments] value in
                    arguments?.updateFormant(value)
                },
                action: {}
            )

        case .volumeInput:
            return ItemListSingleLineInputItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: NSAttributedString(string: "Volume (dB)", textColor: theme.list.itemPrimaryTextColor),
                text: arguments.state.volumeText,
                placeholder: "0",
                type: .decimal,
                sectionId: self.section,
                textUpdated: { [weak arguments] value in
                    arguments?.updateVolume(value)
                },
                action: {}
            )

        case .useByDefault:
            return ItemListSwitchItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: "Use by default",
                value: arguments.state.useByDefault,
                sectionId: self.section,
                style: .blocks,
                updated: { [weak arguments] value in
                    arguments?.toggleUseByDefault(value)
                }
            )

        case .deleteVoice:
            return ItemListActionItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: "Delete Voice",
                kind: .destructive,
                alignment: .natural,
                sectionId: self.section,
                style: .blocks,
                action: { [weak arguments] in
                    arguments?.deleteVoice()
                }
            )
        }
    }
}

// MARK: - Arguments

private final class VoiceStudioVoiceEditorArguments {
    let context: AccountContext
    var state: VoiceStudioVoiceEditorState
    let statePromise: ValuePromise<VoiceStudioVoiceEditorState>
    /// Set by the factory: pop the editor after a save or a delete.
    var pop: (() -> Void)?
    /// Set by the factory: tell the settings screen its state is stale, so the list behind this
    /// one shows the new or deleted voice the moment this one leaves.
    var onChanged: (() -> Void)?

    init(context: AccountContext, existing: VoiceProfile?) {
        self.context = context
        let state = VoiceStudioVoiceEditorState(existing: existing)
        self.state = state
        self.statePromise = ValuePromise<VoiceStudioVoiceEditorState>(state, ignoreRepeated: true)
    }

    private func publish() {
        self.statePromise.set(self.state)
    }

    func updateName(_ value: String) {
        self.state.name = value
        self.publish()
    }

    func updatePitch(_ value: String) {
        self.state.pitchText = value
        self.publish()
    }

    func updateFormant(_ value: String) {
        self.state.formantText = value
        self.publish()
    }

    func updateVolume(_ value: String) {
        self.state.volumeText = value
        self.publish()
    }

    func selectPreset(_ preset: VoiceEffectPreset) {
        self.state.preset = preset
        self.state.pitchText = VoiceStudioVoiceEditorState.text(preset.settings.pitchSemitones)
        self.state.formantText = VoiceStudioVoiceEditorState.text(preset.settings.formantRatio)
        self.state.volumeText = VoiceStudioVoiceEditorState.text(preset.settings.volumeDb)
        self.publish()
    }

    func toggleUseByDefault(_ value: Bool) {
        self.state.useByDefault = value
        self.publish()
    }

    /// Parse a numeric field, accepting a comma decimal separator; an unparsable field falls
    /// back to the preset's value rather than to zero, so a stray keystroke cannot silence a knob.
    private func number(_ text: String, fallback: Float) -> Float {
        let normalized = text.replacingOccurrences(of: ",", with: ".")
        return Float(normalized) ?? fallback
    }

    func saveVoice() {
        let name = self.state.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let preset = self.state.preset.settings
        // `VoiceEffectSettings` clamps every value to its musical range, so what is stored is
        // what will run.
        let effect = VoiceEffectSettings(
            pitchSemitones: self.number(self.state.pitchText, fallback: preset.pitchSemitones),
            formantRatio: self.number(self.state.formantText, fallback: preset.formantRatio),
            volumeDb: self.number(self.state.volumeText, fallback: preset.volumeDb)
        )

        let studio = VoiceStudio.shared
        var profile: VoiceProfile
        if let profileId = self.state.profileId, let existing = studio.profiles.profile(id: profileId) {
            profile = existing
            profile.name = String(name.prefix(64))
            profile.effect = effect
            profile.isGlobalDefault = self.state.useByDefault
        } else {
            profile = VoiceProfile(name: String(name.prefix(64)), effect: effect, isGlobalDefault: self.state.useByDefault)
        }
        // `save` only rejects an empty or over-long name; both are guarded above, so a failure here
        // would be a storage problem, and dropping the edit is better than throwing in a tap handler.
        _ = try? studio.profiles.save(profile)

        self.onChanged?()
        self.pop?()
    }

    func deleteVoice() {
        guard let profileId = self.state.profileId else { return }
        VoiceStudio.shared.profiles.delete(id: profileId)
        self.onChanged?()
        self.pop?()
    }
}

// MARK: - Screen

extension VoiceStudio {
    /// The editor behind "Create your own voice" and behind every custom profile row: name,
    /// preset, pitch in semitones, formant, volume, whether the voice is the active one, and —
    /// when editing — delete. Saving goes through `VoiceProfileStore.save`, the same call the
    /// preset rows use, so there is one write path and one "only one global default" rule.
    func makeVoiceEditorScreen(context: AccountContext, existing: VoiceProfile?, onChanged: (() -> Void)?) -> ViewController {
        let arguments = VoiceStudioVoiceEditorArguments(context: context, existing: existing)
        arguments.onChanged = onChanged

        // Built outside the `map` below on purpose: that closure captures `arguments` strongly,
        // and a `[weak arguments]` declared inside it is a compile error (ImplicitStrongCapture).
        let saveVoiceAction: () -> Void = { [weak arguments] in
            arguments?.saveVoice()
        }

        let signal = combineLatest(context.sharedContext.presentationData, arguments.statePromise.get())
        |> deliverOnMainQueue
        |> map { presentationData, state -> (ItemListControllerState, (ItemListNodeState, Any)) in
            arguments.state = state

            var entries: [VoiceStudioVoiceEditorEntry] = []
            entries.append(.nameInput)
            entries.append(.presetHeader)
            for preset in VoiceEffectPreset.allCases {
                entries.append(.preset(preset))
            }
            entries.append(.pitchInput)
            entries.append(.formantInput)
            entries.append(.volumeInput)
            entries.append(.useByDefault)
            if state.profileId != nil {
                entries.append(.deleteVoice)
            }

            let canSave = !state.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let controllerState = ItemListControllerState(
                presentationData: ItemListPresentationData(presentationData),
                title: .text(existing?.name ?? "New Voice"),
                leftNavigationButton: nil,
                rightNavigationButton: ItemListNavigationButton(content: .text("Save"), style: .bold, enabled: canSave, action: saveVoiceAction),
                backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
            )
            let listState = ItemListNodeState(
                presentationData: ItemListPresentationData(presentationData),
                entries: entries,
                style: .blocks
            )
            return (controllerState, (listState, arguments))
        }

        let controller = ItemListController(context: context, state: signal)
        arguments.pop = { [weak controller] in
            let _ = (controller?.navigationController as? NavigationController)?.popViewController(animated: true)
        }
        return controller
    }
}
