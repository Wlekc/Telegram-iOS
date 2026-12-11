import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramPresentationData
import ItemListUI
import AccountContext
import UniformTypeIdentifiers
import VoiceStudioModelManager
import ZipArchive

// MARK: - State

/// What the models screen shows: every imported model (accepted or not), whether an import is
/// running, and the last outcome worth reading — an import result, a licence text, an error.
private struct VoiceStudioModelsState: Equatable {
    var models: [ModelDescriptor]
    var isImporting: Bool
    var statusText: String?
    /// The model whose licence text is currently shown; tapping it again accepts. Two taps on
    /// purpose: the first shows what would be accepted, so nobody enables a model blind.
    var pendingLicenseIdentifier: String?

    init(models: [ModelDescriptor]) {
        self.models = models
        self.isImporting = false
        self.statusText = nil
        self.pendingLicenseIdentifier = nil
    }
}

// MARK: - Import helpers

private enum VoiceStudioModelImport {
    /// The containers `ModelManager` accepts. The Core ML types are the ones declared in the
    /// app's Info.plist (`UTImportedTypeDeclarations`), which is what lets the Files picker
    /// offer `.mlmodel`/`.mlpackage`/`.mlmodelc` files at all; `.zip` is a system type.
    static let supportedContentTypes: [UTType] = [
        UTType(importedAs: "org.telegram.Telegram-iOS.mlmodelc"),
        UTType(importedAs: "org.telegram.Telegram-iOS.mlmodel"),
        UTType(importedAs: "org.telegram.Telegram-iOS.mlpackage"),
        .zip,
    ]

    static let supportedExtensions: Set<String> = ["mlmodelc", "mlmodel", "mlpackage"]

    /// Import one picked file. Runs off the main thread: hashing and copying a model that may
    /// be hundreds of megabytes must not freeze the list.
    ///
    /// A `.zip` is unpacked first and the model inside it is imported, because the manager
    /// stores a model as a file it can compile/load — handing it the archive itself would
    /// import fine and then fail at load time, which is the worst place to discover it.
    /// Returns the imported descriptor, or a user-readable error.
    static func importPickedFile(at url: URL) -> (descriptor: ModelDescriptor?, errorText: String?) {
        var sourceURL = url
        var licenseText: String?
        var unpackDirectory: URL?

        if url.pathExtension.lowercased() == "zip" {
            let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("voice-studio-import-\(UUID().uuidString.lowercased())", isDirectory: true)
            unpackDirectory = directory
            guard SSZipArchive.unzipFile(atPath: url.path, toDestination: directory.path) else {
                return (nil, "Could not unpack the archive. It may be corrupted or not a real zip file.")
            }
            guard let candidate = self.modelCandidate(in: directory) else {
                return (nil, "The archive does not contain a .mlmodel, .mlpackage or .mlmodelc model.")
            }
            sourceURL = candidate
            licenseText = self.licenseText(in: directory)
        }

        var descriptor: ModelDescriptor?
        var failure: ModelManagerError?
        _ = VoiceStudio.shared.models.importModel(
            from: sourceURL,
            displayName: url.deletingPathExtension().lastPathComponent,
            licenseText: licenseText,
            source: "Files"
        ).start(next: { imported in
            descriptor = imported
        }, error: { error in
            failure = error
        }, completed: {
        })

        if let unpackDirectory = unpackDirectory {
            try? FileManager.default.removeItem(at: unpackDirectory)
        }

        if let descriptor = descriptor {
            return (descriptor, nil)
        }
        return (nil, failure.map { self.errorText(for: $0) } ?? "The model could not be imported.")
    }

    /// The shallowest model inside an unpacked archive: a `.mlpackage`/`.mlmodelc` is a
    /// directory, so its members show up in the same walk — depth is what keeps the package
    /// itself winning over anything inside it. `__MACOSX` resource forks are skipped.
    private static func modelCandidate(in directory: URL) -> URL? {
        var candidates: [URL] = []
        if let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil, options: [], errorHandler: nil) {
            for case let url as URL in enumerator {
                if url.pathComponents.contains("__MACOSX") {
                    continue
                }
                if self.supportedExtensions.contains(url.pathExtension.lowercased()) {
                    candidates.append(url)
                }
            }
        }
        return candidates.sorted { lhs, rhs in
            if lhs.pathComponents.count != rhs.pathComponents.count {
                return lhs.pathComponents.count < rhs.pathComponents.count
            }
            return lhs.path < rhs.path
        }.first
    }

    private static func licenseText(in directory: URL) -> String? {
        for name in ["LICENSE", "LICENSE.txt", "LICENSE.md", "LICENCE", "COPYING", "README.md", "README.txt"] {
            let candidate = directory.appendingPathComponent(name)
            if let data = try? Data(contentsOf: candidate), let text = String(data: data, encoding: .utf8), !text.isEmpty {
                return String(text.prefix(8000))
            }
        }
        return nil
    }

    static func errorText(for error: ModelManagerError) -> String {
        switch error {
        case .fileNotFound:
            return "The picked file could not be read."
        case .unsupportedFormat:
            return "Unsupported file. Use a .mlmodelc, .mlmodel, .mlpackage file, or a .zip containing one of these."
        case let .tooLarge(limit, _):
            let megabytes = Int(limit / (1024 * 1024))
            return "The file is larger than the \(megabytes) MB limit."
        case .downloadFailed, .checksumMismatch:
            return "The file could not be read or verified."
        case .downloadRejected:
            return "The file was rejected."
        case .compilationFailed:
            return "The model could not be compiled by Core ML."
        case .incompatibleModel:
            return "Core ML could not load this model."
        case .noLicenseAccepted:
            return "Accept the model's licence before using it."
        case .storageUnavailable:
            return "Not enough free space to import this model."
        }
    }

    static func sizeText(for bytes: Int64) -> String {
        return String(format: "%.1f MB", Double(bytes) / 1_000_000.0)
    }
}

private final class VoiceStudioModelPickerDelegate: NSObject, UIDocumentPickerDelegate {
    private let completion: (URL?) -> Void

    init(completion: @escaping (URL?) -> Void) {
        self.completion = completion
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        self.completion(urls.first)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        self.completion(nil)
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
                text: .plain("Supported files: .mlmodelc, .mlmodel, .mlpackage, or a .zip containing one of these. PyTorch weights (.pth, .onnx, RVC) are not supported — Core ML cannot run them."),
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
            let status = descriptor.licenseAccepted ? "Ready" : "License required — tap to review"
            return ItemListCheckboxItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: descriptor.displayName,
                subtitle: "\(descriptor.format.rawValue) • \(VoiceStudioModelImport.sizeText(for: descriptor.byteSize)) • \(status)",
                style: .left,
                checked: descriptor.licenseAccepted,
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
        let state = VoiceStudioModelsState(models: VoiceStudio.shared.models.models())
        self.state = state
        self.statePromise = ValuePromise<VoiceStudioModelsState>(state, ignoreRepeated: true)
    }

    private func publish() {
        self.statePromise.set(self.state)
    }

    /// Re-read the manager's index. Called after every mutation, so the list shows what is
    /// actually stored, not what this screen thinks happened.
    private func reload(statusText: String?) {
        self.state.models = VoiceStudio.shared.models.models()
        if let pending = self.state.pendingLicenseIdentifier,
           self.state.models.first(where: { $0.identifier == pending })?.licenseAccepted != false {
            self.state.pendingLicenseIdentifier = nil
        }
        if let statusText = statusText {
            self.state.statusText = statusText
        }
        self.publish()
        self.onChanged?()
    }

    func tapModel(_ descriptor: ModelDescriptor) {
        if descriptor.licenseAccepted {
            self.state.statusText = "\(descriptor.displayName) is ready. Open a voice and select it under AI MODEL in the voice editor."
            self.publish()
            return
        }
        if self.state.pendingLicenseIdentifier != descriptor.identifier {
            self.state.pendingLicenseIdentifier = descriptor.identifier
            if let licenseText = descriptor.licenseText, !licenseText.isEmpty {
                self.state.statusText = "License for \(descriptor.displayName):\n\(licenseText)\n\nTap the model again to accept."
            } else {
                self.state.statusText = "No license text was supplied for \(descriptor.displayName). Tap it again to accept and enable it."
            }
            self.publish()
            return
        }
        _ = VoiceStudio.shared.models.acceptLicense(identifier: descriptor.identifier)
        self.state.pendingLicenseIdentifier = nil
        self.reload(statusText: "License accepted for \(descriptor.displayName). Select it in a voice under AI MODEL.")
    }

    func deleteModel(_ descriptor: ModelDescriptor) {
        let identifier = descriptor.identifier
        let name = descriptor.displayName
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // Voices pointing at a deleted model would silently fall back to DSP-only; clear the
            // reference instead, so what the editor shows is what will run.
            for profile in VoiceStudio.shared.profilesList() where profile.modelIdentifier == identifier {
                var updated = profile
                updated.modelIdentifier = nil
                _ = try? VoiceStudio.shared.profiles.save(updated)
            }
            _ = VoiceStudio.shared.models.deleteModel(identifier: identifier).start()
            DispatchQueue.main.async {
                self?.state.isImporting = false
                self?.reload(statusText: "Deleted \(name).")
            }
        }
    }

    func importPicked(_ url: URL) {
        guard !self.state.isImporting else { return }
        self.state.isImporting = true
        self.state.statusText = "Importing \(url.lastPathComponent)…"
        self.publish()

        // The import copy is asked for (`asCopy: true`), but hold the picked URL open for the
        // whole read anyway: hashing and copying happen on the background queue below.
        let isScoped = url.startAccessingSecurityScopedResource()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = VoiceStudioModelImport.importPickedFile(at: url)
            if isScoped {
                url.stopAccessingSecurityScopedResource()
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.state.isImporting = false
                if let descriptor = result.descriptor {
                    if descriptor.licenseAccepted {
                        self.reload(statusText: "Imported \(descriptor.displayName). It is ready — select it in a voice under AI MODEL.")
                    } else {
                        self.reload(statusText: "Imported \(descriptor.displayName). Tap it to review its license, then tap again to accept.")
                    }
                } else {
                    self.reload(statusText: result.errorText ?? "The model could not be imported.")
                }
            }
        }
    }
}

// MARK: - Screen

extension VoiceStudio {
    /// The AI models screen behind the AI Models row: import from Files, review and accept a
    /// model's licence, delete a model (swipe). Selecting which model a voice uses happens in
    /// the voice editor, under AI MODEL — this screen only manages what is stored.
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
            let delegate = VoiceStudioModelPickerDelegate { [weak arguments] url in
                arguments?.pickerDelegate = nil
                if let url = url {
                    arguments?.importPicked(url)
                }
            }
            arguments.pickerDelegate = delegate
            picker.delegate = delegate
            picker.allowsMultipleSelection = false
            if let popover = picker.popoverPresentationController {
                popover.sourceView = controller.view
                popover.sourceRect = CGRect(x: controller.view.bounds.midX, y: controller.view.bounds.midY, width: 1.0, height: 1.0)
            }
            controller.present(picker, animated: true)
        }
        return controller
    }
}
