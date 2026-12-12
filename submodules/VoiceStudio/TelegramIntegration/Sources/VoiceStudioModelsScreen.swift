import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramPresentationData
import ItemListUI
import AccountContext
import UniformTypeIdentifiers
import VoiceStudioModelManager

// MARK: - State

/// What the models screen shows: every imported file, whether an import is running, and the last
/// outcome worth reading.
private struct VoiceStudioModelsState: Equatable {
    var models: [ModelDescriptor]
    var selectedIdentifier: String?
    var isImporting: Bool
    var statusText: String?

    init(models: [ModelDescriptor]) {
        self.models = models
        self.selectedIdentifier = VoiceStudio.shared.selectedCharacterModelIdentifier
        self.isImporting = false
        self.statusText = nil
    }
}

// MARK: - Import helpers

private enum VoiceStudioModelImport {
    /// The containers the manager accepts. The ONNX types are declared in the app's Info.plist
    /// (`UTImportedTypeDeclarations`), which is what lets the Files picker offer `.onnx` and
    /// `.index` files at all.
    static let supportedContentTypes: [UTType] = [
        UTType(importedAs: "org.telegram.Telegram-iOS.onnx"),
        UTType(importedAs: "org.telegram.Telegram-iOS.index"),
    ]

    static func errorText(for error: ModelManagerError) -> String {
        switch error {
        case .fileNotFound:
            return "The picked file could not be read."
        case .unsupportedFormat:
            return "Unsupported file. Use an .onnx model file (and optionally its .index)."
        case let .tooLarge(limit, _):
            let megabytes = Int(limit / (1024 * 1024))
            return "The file is larger than the \(megabytes) MB limit."
        case .storageUnavailable:
            return "Not enough free space to import this file."
        }
    }

    static func sizeText(for bytes: Int64) -> String {
        return String(format: "%.1f MB", Double(bytes) / 1_000_000.0)
    }

    /// Import every picked file off the main thread, then pair any `.index` with the first
    /// `.onnx` imported in the same batch (or the newest model still missing one). Returns the
    /// user-facing outcome.
    static func importPickedFiles(at urls: [URL]) -> String {
        let manager = VoiceStudio.shared.models
        var importedModel: ModelDescriptor?
        var pendingIndexes: [ModelDescriptor] = []
        var lastError: String?

        for url in urls {
            let isScoped = url.startAccessingSecurityScopedResource()
            var descriptor: ModelDescriptor?
            var failure: ModelManagerError?
            _ = manager.importModel(from: url, source: "Files").start(next: { imported in
                descriptor = imported
            }, error: { error in
                failure = error
            }, completed: {
            })
            if isScoped {
                url.stopAccessingSecurityScopedResource()
            }
            if let descriptor = descriptor {
                if descriptor.format == .onnx {
                    if importedModel == nil {
                        importedModel = descriptor
                    }
                } else {
                    pendingIndexes.append(descriptor)
                }
            } else if let failure = failure {
                lastError = self.errorText(for: failure)
            }
        }

        var paired = 0
        for index in pendingIndexes {
            let target = importedModel ?? manager.usableModels().first(where: { $0.indexFileName == nil })
            if let target = target, manager.attachIndex(modelIdentifier: target.identifier, indexIdentifier: index.identifier) != nil {
                paired += 1
            }
        }

        if let importedModel = importedModel {
            if paired > 0 {
                return "Imported \(importedModel.displayName) with its index."
            }
            return "Imported \(importedModel.displayName)."
        }
        if paired > 0 {
            return "Index attached to the newest model."
        }
        return lastError ?? "Nothing was imported."
    }
}

private final class VoiceStudioModelPickerDelegate: NSObject, UIDocumentPickerDelegate {
    private let completion: ([URL]) -> Void

    init(completion: @escaping ([URL]) -> Void) {
        self.completion = completion
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        self.completion(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        self.completion([])
    }
}

// MARK: - Entries

private enum VoiceStudioModelsEntry: ItemListNodeEntry {
    case importButton
    case formatsInfo
    case statusText
    case modelsHeader
    case emptyModels
    case model(index: Int, descriptor: ModelDescriptor)

    var section: ItemListSectionId {
        return 0
    }

    var stableId: Int64 {
        switch self {
        case .importButton: return 0
        case .formatsInfo: return 1
        case .statusText: return 2
        case .modelsHeader: return 10
        case .emptyModels: return 11
        case .model(let index, _): return 100 + Int64(index)
        }
    }

    static func <(lhs: VoiceStudioModelsEntry, rhs: VoiceStudioModelsEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! VoiceStudioModelsArguments
        switch self {
        case .importButton:
            return ItemListActionItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: arguments.state.isImporting ? "Importing…" : "Import Model",
                kind: .generic,
                alignment: .center,
                sectionId: self.section,
                style: .blocks,
                action: { [weak arguments] in
                    arguments?.presentPicker?()
                }
            )

        case .formatsInfo:
            return ItemListTextItem(
                presentationData: presentationData,
                text: .plain("Supported files: an .onnx voice model and, optionally, its .index retrieval file. PyTorch weights (.pth) are not supported — convert them to .onnx first."),
                sectionId: self.section
            )

        case .statusText:
            return ItemListTextItem(
                presentationData: presentationData,
                text: .plain(arguments.state.statusText ?? ""),
                sectionId: self.section
            )

        case .modelsHeader:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "MODELS", sectionId: self.section)

        case .emptyModels:
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: "No models imported", label: "",
                sectionId: self.section, style: .blocks,
                disclosureStyle: .none, action: nil
            )

        case .model(_, let descriptor):
            let pairing = descriptor.format == .onnx
                ? (descriptor.indexFileName != nil ? "index attached" : "no index")
                : "retrieval index"
            let isSelected = descriptor.format == .onnx && arguments.state.selectedIdentifier == descriptor.identifier
            return ItemListCheckboxItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: descriptor.displayName,
                subtitle: "\(descriptor.format.rawValue) • \(VoiceStudioModelImport.sizeText(for: descriptor.byteSize)) • \(pairing)\(isSelected ? " • selected" : "")",
                style: .left,
                checked: isSelected,
                zeroSeparatorInsets: false,
                sectionId: self.section,
                action: { [weak arguments] in
                    arguments?.tapModel(descriptor)
                },
                deleteAction: { [weak arguments] in
                    arguments?.deleteModel(descriptor)
                }
            )
        }
    }
}

// MARK: - Arguments

private final class VoiceStudioModelsArguments {
    let context: AccountContext
    var state: VoiceStudioModelsState
    let statePromise: ValuePromise<VoiceStudioModelsState>
    /// Set by the factory: present the Files picker.
    var presentPicker: (() -> Void)?
    /// Set by the factory: tell the settings screen its counts are stale.
    var onChanged: (() -> Void)?
    /// Retained for the picker's lifetime: `UIDocumentPickerViewController.delegate` is weak.
    var pickerDelegate: VoiceStudioModelPickerDelegate?

    init(context: AccountContext) {
        self.context = context
        let state = VoiceStudioModelsState(models: VoiceStudio.shared.allModels())
        self.state = state
        self.statePromise = ValuePromise<VoiceStudioModelsState>(state, ignoreRepeated: true)
    }

    private func publish() {
        self.statePromise.set(self.state)
    }

    /// Re-read the manager's index, so the list shows what is actually stored.
    private func reload(statusText: String?) {
        self.state.models = VoiceStudio.shared.allModels()
        self.state.selectedIdentifier = VoiceStudio.shared.selectedCharacterModelIdentifier
        if let statusText = statusText {
            self.state.statusText = statusText
        }
        self.publish()
        self.onChanged?()
    }

    func tapModel(_ descriptor: ModelDescriptor) {
        if descriptor.format == .onnx {
            // Tapping a model makes it the character voice. Processing stays off until the
            // user also picks Character Voice as the source in the main settings screen.
            VoiceStudio.shared.selectedCharacterModelIdentifier = descriptor.identifier
            self.reload(statusText: "\(descriptor.displayName) selected as the character voice. Pick Character Voice as the source above to use it.")
        } else {
            self.state.statusText = "\(descriptor.displayName) is an unpaired retrieval index. Import it together with its .onnx model, or swipe to delete it."
            self.publish()
        }
    }

    func deleteModel(_ descriptor: ModelDescriptor) {
        let identifier = descriptor.identifier
        let name = descriptor.displayName
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Voices pointing at a deleted model would silently fall back to the effect; clear
            // the reference instead, so what the UI shows is what will run.
            for profile in VoiceStudio.shared.profilesList() where profile.modelIdentifier == identifier {
                var updated = profile
                updated.modelIdentifier = nil
                _ = try? VoiceStudio.shared.profiles.save(updated)
            }
            _ = VoiceStudio.shared.models.deleteModel(identifier: identifier).start()
            if VoiceStudio.shared.selectedCharacterModelIdentifier == identifier {
                VoiceStudio.shared.selectedCharacterModelIdentifier = nil
            }
            DispatchQueue.main.async {
                self?.reload(statusText: "Deleted \(name).")
            }
        }
    }

    func importPicked(_ urls: [URL]) {
        guard !urls.isEmpty, !self.state.isImporting else { return }
        self.state.isImporting = true
        self.state.statusText = "Importing…"
        self.publish()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let status = VoiceStudioModelImport.importPickedFiles(at: urls)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.state.isImporting = false
                self.reload(statusText: status)
            }
        }
    }
}

// MARK: - Screen

extension VoiceStudio {
    /// The AI models screen behind the AI Models row: import `.onnx`/`.index` files from Files
    /// and delete stored models (swipe). Which model a voice uses is chosen in Settings.
    func makeModelsScreen(context: AccountContext, onChanged: (() -> Void)?) -> ViewController {
        let arguments = VoiceStudioModelsArguments(context: context)
        arguments.onChanged = onChanged

        let signal = combineLatest(context.sharedContext.presentationData, arguments.statePromise.get())
        |> deliverOnMainQueue
        |> map { presentationData, state -> (ItemListControllerState, (ItemListNodeState, Any)) in
            arguments.state = state

            var entries: [VoiceStudioModelsEntry] = []
            entries.append(.importButton)
            entries.append(.formatsInfo)
            if state.statusText != nil {
                entries.append(.statusText)
            }
            entries.append(.modelsHeader)
            if state.models.isEmpty {
                entries.append(.emptyModels)
            } else {
                for (index, descriptor) in state.models.enumerated() {
                    entries.append(.model(index: index, descriptor: descriptor))
                }
            }

            let controllerState = ItemListControllerState(
                presentationData: ItemListPresentationData(presentationData),
                title: .text("AI Models"),
                leftNavigationButton: nil,
                rightNavigationButton: nil,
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
        arguments.presentPicker = { [weak controller, weak arguments] in
            guard let controller = controller, let arguments = arguments, !arguments.state.isImporting else { return }
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: VoiceStudioModelImport.supportedContentTypes, asCopy: true)
            let delegate = VoiceStudioModelPickerDelegate { [weak arguments] urls in
                arguments?.pickerDelegate = nil
                if !urls.isEmpty {
                    arguments?.importPicked(urls)
                }
            }
            arguments.pickerDelegate = delegate
            picker.delegate = delegate
            picker.allowsMultipleSelection = true
            if let popover = picker.popoverPresentationController {
                popover.sourceView = controller.view
                popover.sourceRect = CGRect(x: controller.view.bounds.midX, y: controller.view.bounds.midY, width: 1.0, height: 1.0)
            }
            controller.present(picker, animated: true)
        }
        return controller
    }
}
