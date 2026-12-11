import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramPresentationData
import ItemListUI
import AccountContext
import UniformTypeIdentifiers
import VoiceStudioModelManager
import VoiceStudioRVCOnnx
import ZipArchive

// MARK: - State

/// What the models screen shows: every imported file, the shared voice-engine download state,
/// whether an import is running, and the last outcome worth reading.
private struct VoiceStudioModelsState: Equatable {
    var models: [ModelDescriptor]
    var isImporting: Bool
    var statusText: String?
    var engineReady: Bool
    var isEngineDownloading: Bool
    var engineProgress: Float

    init(models: [ModelDescriptor]) {
        self.models = models
        self.isImporting = false
        self.statusText = nil
        self.engineReady = VoiceEngineStore.isReady()
        self.isEngineDownloading = false
        self.engineProgress = 0
    }
}

// MARK: - Import helpers

private enum VoiceStudioModelImport {
    /// The containers the importer accepts, declared in the app's Info.plist
    /// (`UTImportedTypeDeclarations`) so the Files picker offers them: `.onnx` graphs, `.pth`
    /// checkpoints (converted on-device), retrieval `.index` files, and `.zip` bundles.
    static let supportedContentTypes: [UTType] = [
        UTType(importedAs: "org.telegram.Telegram-iOS.onnx"),
        UTType(importedAs: "org.telegram.Telegram-iOS.index"),
        UTType(importedAs: "org.telegram.Telegram-iOS.pth"),
        .zip,
    ]

    static func errorText(for error: ModelManagerError) -> String {
        switch error {
        case .fileNotFound:
            return "The picked file could not be read."
        case .unsupportedFormat:
            return "Unsupported file. Use an .onnx model, a .pth RVC checkpoint, or a .zip containing one."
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

    /// Convert one `.pth` checkpoint into a stored, selectable character voice. The weights are
    /// streamed into the template graph's external weights file; nothing about the original
    /// checkpoint survives except its tensors, folded where weight-norm requires it.
    static func convertPth(at pthURL: URL, indexURL: URL?) -> String {
        guard let templatesDir = self.templatesDirectory() else {
            return "The bundled voice templates are missing from the app."
        }
        let manager = VoiceStudio.shared.models
        let identifier = UUID().uuidString.lowercased()
        let destDir = manager.voiceDirectoryURL(identifier: identifier)
        do {
            let (sampleRate, _) = try PthConverter.convert(pthURL: pthURL, indexURL: indexURL, destDir: destDir, templatesDir: templatesDir)
            let hasIndex = indexURL != nil && FileManager.default.fileExists(atPath: destDir.appendingPathComponent("voice.index").path)
            let descriptor = manager.registerConvertedVoice(
                identifier: identifier,
                displayName: pthURL.deletingPathExtension().lastPathComponent,
                byteSize: self.directorySize(destDir),
                checksum: VoiceEngineStore.sha256(of: pthURL) ?? "",
                source: "Files (.pth converted on-device)",
                sampleRate: sampleRate,
                hasIndex: hasIndex
            )
            VoiceStudio.shared.selectedCharacterModelIdentifier = descriptor.identifier
            return "Converted \(descriptor.displayName) on-device (\(sampleRate / 1000)k) and selected it as the character voice."
        } catch {
            try? FileManager.default.removeItem(at: destDir)
            if let conversionError = error as? PthConversionError {
                return conversionError.description
            }
            return "Conversion failed: \(error.localizedDescription)"
        }
    }

    static func templatesDirectory() -> URL? {
        let bundleURL = Bundle.main.bundleURL
        if let enumerator = FileManager.default.enumerator(at: bundleURL, includingPropertiesForKeys: nil, options: [], errorHandler: nil) {
            for case let url as URL in enumerator where url.lastPathComponent == "v2_40k.onnx" {
                return url.deletingLastPathComponent()
            }
        }
        return nil
    }

    static func directorySize(_ directory: URL) -> Int64 {
        var total: Int64 = 0
        if let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey], options: [], errorHandler: nil) {
            for case let url as URL in enumerator {
                if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    /// Import every picked file off the main thread. `.onnx`/`.index` go through the manager;
    /// `.pth` checkpoints (and `.pth` files inside `.zip` bundles) are converted on-device.
    /// Returns the user-facing outcome.
    static func importPickedFiles(at urls: [URL]) -> String {
        let manager = VoiceStudio.shared.models
        var importedModel: ModelDescriptor?
        var pendingIndexes: [ModelDescriptor] = []
        var results: [String] = []
        var lastError: String?

        let batchIndexURL = urls.first(where: { $0.pathExtension.lowercased() == "index" })

        func importOnnxOrIndex(_ url: URL) {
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
                if descriptor.format == .index {
                    pendingIndexes.append(descriptor)
                } else if importedModel == nil {
                    importedModel = descriptor
                }
            } else if let failure = failure {
                lastError = self.errorText(for: failure)
            }
        }

        for url in urls {
            switch url.pathExtension.lowercased() {
            case "onnx", "index":
                importOnnxOrIndex(url)
            case "pth":
                let isScoped = url.startAccessingSecurityScopedResource()
                results.append(self.convertPth(at: url, indexURL: batchIndexURL))
                if isScoped {
                    url.stopAccessingSecurityScopedResource()
                }
            case "zip":
                let isScoped = url.startAccessingSecurityScopedResource()
                if let status = self.convertZip(at: url) {
                    results.append(status)
                } else {
                    lastError = "This zip contains no .pth RVC checkpoint."
                }
                if isScoped {
                    url.stopAccessingSecurityScopedResource()
                }
            default:
                lastError = self.errorText(for: .unsupportedFormat)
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
            results.append(paired > 0 ? "Imported \(importedModel.displayName) with its index." : "Imported \(importedModel.displayName).")
        } else if paired > 0 {
            results.append("Index attached to the newest model.")
        }
        if !results.isEmpty {
            return results.joined(separator: " ")
        }
        return lastError ?? "Nothing was imported."
    }

    private static func convertZip(at url: URL) -> String? {
        let unpackDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("voice-studio-zip-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: unpackDir) }
        guard SSZipArchive.unzipFile(atPath: url.path, toDestination: unpackDir.path) else {
            return nil
        }
        var pthURL: URL?
        var indexURL: URL?
        if let enumerator = FileManager.default.enumerator(at: unpackDir, includingPropertiesForKeys: nil, options: [], errorHandler: nil) {
            for case let candidate as URL in enumerator {
                switch candidate.pathExtension.lowercased() {
                case "pth":
                    if pthURL == nil || candidate.pathComponents.count < pthURL!.pathComponents.count {
                        pthURL = candidate
                    }
                case "index":
                    if indexURL == nil {
                        indexURL = candidate
                    }
                default:
                    break
                }
            }
        }
        guard let pth = pthURL else { return nil }
        return self.convertPth(at: pth, indexURL: indexURL)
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

/// Downloads one engine file, reports progress, verifies its SHA-256, and only then calls
/// success. A failed or corrupt download reports failure and leaves nothing counted as ready.
private final class VoiceEngineDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let destination: URL
    private let expectedSHA256: String
    private let onProgress: (Float) -> Void
    private let onFinish: (Bool, String) -> Void
    private var finished = false

    init(destination: URL, expectedSHA256: String, onProgress: @escaping (Float) -> Void, onFinish: @escaping (Bool, String) -> Void) {
        self.destination = destination
        self.expectedSHA256 = expectedSHA256
        self.onProgress = onProgress
        self.onFinish = onFinish
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            self.onProgress(Float(totalBytesWritten) / Float(totalBytesExpectedToWrite))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard !self.finished else { return }
        self.finished = true
        try? FileManager.default.createDirectory(at: self.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: self.destination)
        do {
            try FileManager.default.moveItem(at: location, to: self.destination)
        } catch {
            self.onFinish(false, "Could not store the downloaded voice engine.")
            return
        }
        if VoiceEngineStore.matchesHash(at: self.destination, expected: self.expectedSHA256) {
            self.onFinish(true, "")
        } else {
            try? FileManager.default.removeItem(at: self.destination)
            self.onFinish(false, "The downloaded voice engine failed its integrity check and was discarded. Try again.")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !self.finished, let error = error else { return }
        self.finished = true
        self.onFinish(false, "Voice engine download failed: \(error.localizedDescription)")
    }
}

// MARK: - Entries

private enum VoiceStudioModelsEntry: ItemListNodeEntry {
    case importButton
    case formatsInfo
    case statusText
    case engineRow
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
        case .engineRow: return 3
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
                text: .plain("Supported: .onnx models, .pth RVC checkpoints (converted on-device), their .index retrieval files, and .zip bundles containing them."),
                sectionId: self.section
            )

        case .statusText:
            return ItemListTextItem(
                presentationData: presentationData,
                text: .plain(arguments.state.statusText ?? ""),
                sectionId: self.section
            )

        case .engineRow:
            let title: String
            if arguments.state.engineReady {
                title = "Voice Engine: Downloaded"
            } else if arguments.state.isEngineDownloading {
                title = "Downloading Voice Engine… \(Int(arguments.state.engineProgress * 100))%"
            } else {
                title = "Download Voice Engine (563 MB)"
            }
            return ItemListActionItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: title,
                kind: .generic,
                alignment: .center,
                sectionId: self.section,
                style: .blocks,
                action: { [weak arguments] in
                    arguments?.downloadEngine()
                }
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
            let pairing = descriptor.format != .index
                ? (descriptor.indexFileName != nil ? "index attached" : "no index")
                : "retrieval index"
            let isSelected = descriptor.format != .index && VoiceStudio.shared.selectedCharacterModelIdentifier == descriptor.identifier
            let formatText = descriptor.format == .converted ? "pth voice" : descriptor.format.rawValue
            return ItemListCheckboxItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: descriptor.displayName,
                subtitle: "\(formatText) • \(VoiceStudioModelImport.sizeText(for: descriptor.byteSize)) • \(pairing)\(isSelected ? " • selected" : "")",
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
    /// Retained while a download runs: the delegate and session must outlive the task.
    var engineDownloadSession: URLSession?
    var engineDownloadDelegate: VoiceEngineDownloadDelegate?
    /// 0 = HuBERT next, 1 = RMVPE next, 2 = done.
    private var engineStage: Int = 0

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
        self.state.engineReady = VoiceEngineStore.isReady()
        if let statusText = statusText {
            self.state.statusText = statusText
        }
        self.publish()
        self.onChanged?()
    }

    func tapModel(_ descriptor: ModelDescriptor) {
        if descriptor.format == .index {
            self.state.statusText = "\(descriptor.displayName) is an unpaired retrieval index. Import it together with its model, or swipe to delete it."
            self.publish()
            return
        }
        VoiceStudio.shared.selectedCharacterModelIdentifier = descriptor.identifier
        var status = "\(descriptor.displayName) selected as the character voice."
        if descriptor.format == .converted && !VoiceEngineStore.isReady() {
            status += " Download the voice engine above before recording."
        }
        self.reload(statusText: status)
    }

    func downloadEngine() {
        guard !self.state.isEngineDownloading, !VoiceEngineStore.isReady() else { return }
        self.state.isEngineDownloading = true
        self.state.engineProgress = 0
        // Overall progress spans the two files by size.
        self.engineStage = VoiceEngineStore.isHubertReady() ? 1 : 0
        self.state.statusText = "Downloading the voice engine (HuBERT + RMVPE, 563 MB). Keep the app open."
        self.publish()
        self.startNextEngineFile()
    }

    private func startNextEngineFile() {
        let stage = self.engineStage
        let urlString: String
        let destination: URL
        let expectedSHA256: String
        let stageName: String
        switch stage {
        case 0:
            urlString = VoiceEngineStore.hubertURLString
            destination = VoiceEngineStore.hubertURL
            expectedSHA256 = VoiceEngineStore.hubertSHA256
            stageName = "HuBERT"
        case 1:
            urlString = VoiceEngineStore.rmvpeURLString
            destination = VoiceEngineStore.rmvpeURL
            expectedSHA256 = VoiceEngineStore.rmvpeSHA256
            stageName = "RMVPE"
        default:
            self.finishEngineDownload(success: true, message: "Voice engine downloaded and verified. Converted .pth voices are ready.")
            return
        }
        guard let url = URL(string: urlString) else {
            self.finishEngineDownload(success: false, message: "The voice engine address is invalid.")
            return
        }
        let totalBytes = Float(VoiceEngineStore.hubertByteSize + VoiceEngineStore.rmvpeByteSize)
        let baseProgress: Float = stage == 1 ? Float(VoiceEngineStore.hubertByteSize) / totalBytes : 0
        let delegate = VoiceEngineDownloadDelegate(
            destination: destination,
            expectedSHA256: expectedSHA256,
            onProgress: { [weak self] fraction in
                guard let self = self else { return }
                self.state.engineProgress = baseProgress + fraction * (stage == 0 ? Float(VoiceEngineStore.hubertByteSize) / totalBytes : Float(VoiceEngineStore.rmvpeByteSize) / totalBytes)
                self.state.statusText = "Downloading \(stageName)… \(Int(self.state.engineProgress * 100))%"
                self.publish()
            },
            onFinish: { [weak self] success, message in
                guard let self = self else { return }
                if success {
                    self.engineStage += 1
                    self.startNextEngineFile()
                } else {
                    self.finishEngineDownload(success: false, message: message.isEmpty ? "Voice engine download failed." : message)
                }
            }
        )
        self.engineDownloadDelegate = delegate
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: .main)
        self.engineDownloadSession = session
        session.downloadTask(with: url).resume()
    }

    private func finishEngineDownload(success: Bool, message: String) {
        self.state.isEngineDownloading = false
        self.engineDownloadSession?.invalidateAndCancel()
        self.engineDownloadSession = nil
        self.engineDownloadDelegate = nil
        self.reload(statusText: message)
    }

    func deleteModel(_ descriptor: ModelDescriptor) {
        let identifier = descriptor.identifier
        let name = descriptor.displayName
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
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
    /// The AI models screen behind the AI Models row: import `.onnx` models and `.pth`
    /// checkpoints (converted on-device), download the shared voice engine, pick the character
    /// voice by tapping it, and delete stored models (swipe).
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
            entries.append(.engineRow)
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
