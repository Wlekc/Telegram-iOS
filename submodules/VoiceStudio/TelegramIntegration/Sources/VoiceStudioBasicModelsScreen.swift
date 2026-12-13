import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramPresentationData
import ItemListUI
import AccountContext
import UniformTypeIdentifiers
import VoiceStudioModelManager

private struct VoiceStudioBasicModelsState: Equatable {
    var hubert: BasicModelDescriptor?
    var isImporting: Bool = false
    var statusText: String?
}

private enum VoiceStudioBasicModelsEntry: ItemListNodeEntry {
    case importButton
    case statusText
    case header
    case hubertInfo
    case deleteButton

    var section: ItemListSectionId {
        return 0
    }

    var stableId: Int64 {
        switch self {
        case .importButton: return 0
        case .statusText: return 1
        case .header: return 10
        case .hubertInfo: return 11
        case .deleteButton: return 12
        }
    }

    static func < (lhs: VoiceStudioBasicModelsEntry, rhs: VoiceStudioBasicModelsEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! VoiceStudioBasicModelsArguments
        switch self {
        case .importButton:
            return ItemListActionItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: arguments.state.isImporting ? "Importing…" : "Import HuBERT (.onnx)",
                kind: .generic,
                alignment: .center,
                sectionId: self.section,
                style: .blocks,
                action: { [weak arguments] in
                    arguments?.presentPicker?()
                }
            )
        case .statusText:
            return ItemListTextItem(
                presentationData: presentationData,
                text: .plain(arguments.state.statusText ?? ""),
                sectionId: self.section
            )
        case .header:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "BASIC MODELS", sectionId: self.section)
        case .hubertInfo:
            let text: String
            if let hubert = arguments.state.hubert {
                let megabytes = Double(hubert.byteSize) / 1_000_000.0
                text = String(format: "HuBERT imported (%.1f MB). Needed for synthesizer-only voice models.", megabytes)
            } else {
                text = "HuBERT is not imported. Synthesizer-only models need it; full-pipeline models do not."
            }
            return ItemListTextItem(
                presentationData: presentationData,
                text: .plain(text),
                sectionId: self.section
            )
        case .deleteButton:
            return ItemListActionItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: "Delete HuBERT",
                kind: .destructive,
                alignment: .center,
                sectionId: self.section,
                style: .blocks,
                action: { [weak arguments] in
                    arguments?.deleteHubert()
                }
            )
        }
    }
}

private final class VoiceStudioBasicModelPickerDelegate: NSObject, UIDocumentPickerDelegate {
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

private final class VoiceStudioBasicModelsArguments {
    var state: VoiceStudioBasicModelsState
    let statePromise: ValuePromise<VoiceStudioBasicModelsState>
    var presentPicker: (() -> Void)?
    var onChanged: (() -> Void)?
    var pickerDelegate: VoiceStudioBasicModelPickerDelegate?

    init() {
        self.state = VoiceStudioBasicModelsState(hubert: VoiceStudio.shared.models.basicModelDescriptor(for: .hubert))
        self.statePromise = ValuePromise<VoiceStudioBasicModelsState>(self.state, ignoreRepeated: true)
    }

    private func reload(statusText: String?) {
        self.state.hubert = VoiceStudio.shared.models.basicModelDescriptor(for: .hubert)
        if let statusText = statusText {
            self.state.statusText = statusText
        }
        self.statePromise.set(self.state)
        self.onChanged?()
    }

    func deleteHubert() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try VoiceStudio.shared.models.deleteBasicModel(kind: .hubert)
                DispatchQueue.main.async {
                    self?.reload(statusText: "HuBERT deleted.")
                }
            } catch {
                DispatchQueue.main.async {
                    self?.reload(statusText: "Could not delete HuBERT.")
                }
            }
        }
    }

    func importPicked(_ urls: [URL]) {
        guard let url = urls.first, !self.state.isImporting else {
            return
        }
        self.state.isImporting = true
        self.state.statusText = "Importing…"
        self.statePromise.set(self.state)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let scoped = url.startAccessingSecurityScopedResource()
            let result: Result<BasicModelDescriptor, Error>
            do {
                result = .success(try VoiceStudio.shared.models.importBasicModel(from: url, kind: .hubert))
            } catch {
                result = .failure(error)
            }
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
            DispatchQueue.main.async {
                guard let self = self else {
                    return
                }
                self.state.isImporting = false
                switch result {
                case .success:
                    self.reload(statusText: "HuBERT imported.")
                case let .failure(error):
                    self.reload(statusText: self.errorText(error))
                }
            }
        }
    }

    private func errorText(_ error: Error) -> String {
        if let managerError = error as? ModelManagerError {
            switch managerError {
            case .unsupportedFormat:
                return "Not an .onnx file."
            case .fileNotFound:
                return "The picked file could not be read."
            case let .tooLarge(limit, _):
                return "The file is larger than the \(Int(limit / (1024 * 1024))) MB limit."
            case .storageUnavailable:
                return "Not enough free space to import this file."
            }
        }
        return "Could not import HuBERT."
    }
}

extension VoiceStudio {
    /// The basic-models screen: the shared HuBERT graph every
    /// synthesizer-only voice needs. One file, stored once.
    func makeBasicModelsScreen(context: AccountContext, onChanged: (() -> Void)? = nil) -> ViewController {
        let arguments = VoiceStudioBasicModelsArguments()
        arguments.onChanged = onChanged

        let signal = combineLatest(context.sharedContext.presentationData, arguments.statePromise.get())
        |> deliverOnMainQueue
        |> map { presentationData, state -> (ItemListControllerState, (ItemListNodeState, Any)) in
            arguments.state = state
            var entries: [VoiceStudioBasicModelsEntry] = [.importButton]
            if state.statusText != nil {
                entries.append(.statusText)
            }
            entries.append(.header)
            entries.append(.hubertInfo)
            if state.hubert != nil {
                entries.append(.deleteButton)
            }
            let controllerState = ItemListControllerState(
                presentationData: ItemListPresentationData(presentationData),
                title: .text("Basic Models"),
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
            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: [UTType(importedAs: "org.telegram.Telegram-iOS.onnx")],
                asCopy: true
            )
            let delegate = VoiceStudioBasicModelPickerDelegate { [weak arguments] urls in
                arguments?.pickerDelegate = nil
                if !urls.isEmpty {
                    arguments?.importPicked(urls)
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
