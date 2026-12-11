import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramPresentationData
import ItemListUI
import AccountContext
import VoiceStudioAudioEngine
import VoiceStudioModelManager
import VoiceStudioVoiceProfiles

// MARK: - State

/// What the editor edits: the name, the preset the voice is built from, the two ratios that make
/// it the user's own voice rather than a preset, and whether saving it makes it the active one.
/// A nil `profileId` means a new voice is being created.
private struct VoiceStudioVoiceEditorState: Equatable {
    var profileId: String?
    var name: String
    var preset: AudioEffectFactory.Preset
    var pitchText: String
    var formantText: String
    var useByDefault: Bool
    /// The AI model this voice runs before its DSP chain, or nil for DSP-only. Only
    /// licence-accepted models are offered (`usableModels`); an imported model whose licence has
    /// not been accepted yet cannot be picked here.
    var modelIdentifier: String?
    var availableModels: [ModelDescriptor]

    init(existing: VoiceProfile?) {
        self.availableModels = VoiceStudio.shared.usableModels()
        if let existing = existing {
            self.profileId = existing.id
            self.name = existing.name
            let extracted = VoiceStudioVoiceEditorScreen.extract(from: existing.chain)
            self.preset = extracted.preset
            self.pitchText = String(format: "%.2f", extracted.pitch)
            self.formantText = String(format: "%.2f", extracted.formant)
            self.useByDefault = existing.isGlobalDefault
            self.modelIdentifier = existing.modelIdentifier
        } else {
            self.profileId = nil
            self.name = ""
            self.preset = .natural
            self.pitchText = "1.00"
            self.formantText = "1.00"
            self.modelIdentifier = nil
            // A voice the user just created is the one they want to hear, so it starts active and
            // can be switched off on this very screen.
            self.useByDefault = true
        }
    }
}

/// Chain construction and the reverse: reading a saved chain back into the four fields the editor
/// shows. Both live here so what the screen writes and what it reads cannot drift apart.
private enum VoiceStudioVoiceEditorScreen {
    /// The chain a custom voice is: the chosen preset with a pitch shifter carrying the user's two
    /// ratios. Presets that already shift (Deep, Bright) get their ratios replaced rather than a
    /// second shifter appended, so the chain stays one pass through the DSP.
    static func makeChain(preset: AudioEffectFactory.Preset, pitch: Float, formant: Float) -> AudioEffectFactory.ChainSpec {
        var effects = preset.spec.effects
        if let index = effects.firstIndex(where: { $0.identifier == "pitchShift" }) {
            effects[index].parameters["enabled"] = 1
            effects[index].parameters["pitch"] = pitch
            effects[index].parameters["formant"] = formant
        } else {
            effects.append(AudioEffectFactory.EffectSpec(identifier: "pitchShift", parameters: ["enabled": 1, "pitch": pitch, "formant": formant]))
        }
        return AudioEffectFactory.ChainSpec(effects: effects)
    }

    /// Read a chain back: the ratios come off the shifter, and the preset is whichever one matches
    /// once the shifter is taken out of both — that is what makes Deep → tweak → save → reopen show
    /// Deep again instead of falling back to Natural.
    static func extract(from chain: AudioEffectFactory.ChainSpec) -> (preset: AudioEffectFactory.Preset, pitch: Float, formant: Float) {
        var pitch: Float = 1.0
        var formant: Float = 1.0
        var base = AudioEffectFactory.ChainSpec(effects: [])
        for effect in chain.effects {
            if effect.identifier == "pitchShift" {
                pitch = effect.parameters["pitch"] ?? 1.0
                formant = effect.parameters["formant"] ?? 1.0
            } else {
                base.effects.append(effect)
            }
        }
        func withoutShifter(_ spec: AudioEffectFactory.ChainSpec) -> AudioEffectFactory.ChainSpec {
            return AudioEffectFactory.ChainSpec(effects: spec.effects.filter { $0.identifier != "pitchShift" })
        }
        let preset = AudioEffectFactory.Preset.allCases.first(where: { withoutShifter($0.spec) == withoutShifter(base) }) ?? .natural
        return (preset, pitch, formant)
    }

    /// The pitch shifter only accepts 0.5…2.0 and clamps whatever it is given, so the screen
    /// clamps first: what is stored is what will run, not a value silently corrected later. An
    /// empty or unparsable field means "no shift".
    static func clampedRatio(_ text: String) -> Float {
        let normalized = text.replacingOccurrences(of: ",", with: ".")
        guard let value = Float(normalized) else { return 1.0 }
        return min(max(value, 0.5), 2.0)
    }
}

// MARK: - Entries

private enum VoiceStudioVoiceEditorEntry: ItemListNodeEntry {
    case nameInput
    case presetHeader
    case preset(AudioEffectFactory.Preset)
    case pitchInput
    case formantInput
    case modelHeader
    case noModel
    case model(index: Int, descriptor: ModelDescriptor)
    case useByDefault
    case deleteVoice

    var section: ItemListSectionId {
        switch self {
        case .nameInput, .presetHeader, .preset, .pitchInput, .formantInput, .modelHeader, .noModel, .model, .useByDefault:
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
        case .preset(let preset): return 20 + Int64(AudioEffectFactory.Preset.allCases.firstIndex(of: preset) ?? 0)
        case .pitchInput: return 30
        case .formantInput: return 31
        case .modelHeader: return 40
        case .noModel: return 41
        case .model(let index, _): return 50 + Int64(index)
        case .useByDefault: return 90
        case .deleteVoice: return 100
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
                title: NSAttributedString(string: "Pitch", textColor: theme.list.itemPrimaryTextColor),
                text: arguments.state.pitchText,
                placeholder: "1.00",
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

        case .modelHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "AI MODEL", sectionId: self.section)

        case .noModel:
            return ItemListCheckboxItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: "No AI model",
                style: .right,
                checked: arguments.state.modelIdentifier == nil,
                zeroSeparatorInsets: false,
                sectionId: self.section,
                action: { [weak arguments] in
                    arguments?.selectModel(nil)
                }
            )

        case .model(_, let descriptor):
            let sizeLabel = String(format: "%.1f MB", Double(descriptor.byteSize) / 1_000_000.0)
            return ItemListCheckboxItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: descriptor.displayName,
                subtitle: "\(descriptor.format.rawValue) • \(sizeLabel)",
                style: .right,
                checked: arguments.state.modelIdentifier == descriptor.identifier,
                zeroSeparatorInsets: false,
                sectionId: self.section,
                action: { [weak arguments] in
                    arguments?.selectModel(descriptor.identifier)
                }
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

    func selectPreset(_ preset: AudioEffectFactory.Preset) {
        self.state.preset = preset
        self.publish()
    }

    func toggleUseByDefault(_ value: Bool) {
        self.state.useByDefault = value
        self.publish()
    }

    func selectModel(_ identifier: String?) {
        self.state.modelIdentifier = identifier
        self.publish()
    }

    func saveVoice() {
        let name = self.state.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let chain = VoiceStudioVoiceEditorScreen.makeChain(
            preset: self.state.preset,
            pitch: VoiceStudioVoiceEditorScreen.clampedRatio(self.state.pitchText),
            formant: VoiceStudioVoiceEditorScreen.clampedRatio(self.state.formantText)
        )

        let studio = VoiceStudio.shared
        var profile: VoiceProfile
        if let profileId = self.state.profileId, let existing = studio.profiles.profile(id: profileId) {
            profile = existing
            profile.name = String(name.prefix(64))
            profile.chain = chain
            profile.modelIdentifier = self.state.modelIdentifier
            profile.isGlobalDefault = self.state.useByDefault
        } else {
            profile = VoiceProfile(name: String(name.prefix(64)), chain: chain, modelIdentifier: self.state.modelIdentifier, isGlobalDefault: self.state.useByDefault)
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
    /// preset, the two ratios, whether the voice is the active one, and — when editing — delete.
    /// Saving goes through `VoiceProfileStore.save`, the same call the preset rows use, so there is
    /// one write path and one "only one global default" rule.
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
            for preset in AudioEffectFactory.Preset.allCases {
                entries.append(.preset(preset))
            }
            entries.append(.pitchInput)
            entries.append(.formantInput)
            entries.append(.modelHeader)
            entries.append(.noModel)
            for (index, descriptor) in state.availableModels.enumerated() {
                entries.append(.model(index: index, descriptor: descriptor))
            }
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
