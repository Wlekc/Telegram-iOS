import Foundation
import UIKit
import Display
import AccountContext
import ItemListUI
import PresentationDataUtils
import SwiftSignalKit
import TelegramPresentationData
import UniformTypeIdentifiers
import WleGramPlugins

private struct WleGramPluginsState: Equatable {
    var plugins: [StoredPlugin]
    var isImporting: Bool = false
    var statusText: String?
}

private enum WleGramPluginsEntry: ItemListNodeEntry {
    case importButton
    case statusText
    case header
    case empty
    case plugin(index: Int, plugin: StoredPlugin)

    var section: ItemListSectionId {
        return 0
    }

    var stableId: Int64 {
        switch self {
        case .importButton: return 0
        case .statusText: return 1
        case .header: return 10
        case .empty: return 11
        case let .plugin(index, _): return 100 + Int64(index)
        }
    }

    static func < (lhs: WleGramPluginsEntry, rhs: WleGramPluginsEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! WleGramPluginsArguments
        switch self {
        case .importButton:
            return ItemListActionItem(
                presentationData: presentationData, systemStyle: .glass,
                title: arguments.state.isImporting ? "Добавление…" : "Добавить плагин",
                kind: .generic, alignment: .center,
                sectionId: self.section, style: .blocks,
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
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "ПЛАГИНЫ", sectionId: self.section)
        case .empty:
            return ItemListTextItem(
                presentationData: presentationData,
                text: .plain("Плагинов пока нет. Нажмите «Добавить плагин» и выберите файл плагина в «Файлах». Включённые плагины с действием «log» записываются в системный журнал при новых и удалённых сообщениях; редактирование сообщений пока не отслеживается."),
                sectionId: self.section
            )
        case let .plugin(_, plugin):
            return ItemListCheckboxItem(
                presentationData: presentationData,
                systemStyle: .glass,
                title: plugin.manifest.name,
                subtitle: "\(plugin.manifest.author) • \(plugin.manifest.enabled ? "включён" : "выключен")",
                style: .left,
                checked: plugin.manifest.enabled,
                zeroSeparatorInsets: false,
                sectionId: self.section,
                action: { [weak arguments] in
                    arguments?.togglePlugin(plugin)
                },
                deleteAction: { [weak arguments] in
                    arguments?.deletePlugin(plugin)
                }
            )
        }
    }
}

private final class WleGramPluginPickerDelegate: NSObject, UIDocumentPickerDelegate {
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

private final class WleGramPluginsArguments {
    let store: PluginStore
    var state: WleGramPluginsState
    let statePromise: ValuePromise<WleGramPluginsState>
    var presentPicker: (() -> Void)?
    var pickerDelegate: WleGramPluginPickerDelegate?

    init(store: PluginStore) {
        self.store = store
        self.state = WleGramPluginsState(plugins: store.listPlugins().plugins)
        self.statePromise = ValuePromise<WleGramPluginsState>(self.state, ignoreRepeated: true)
    }

    private func reload(statusText: String?) {
        self.state.plugins = self.store.listPlugins().plugins
        if let statusText = statusText {
            self.state.statusText = statusText
        }
        self.statePromise.set(self.state)
    }

    func togglePlugin(_ plugin: StoredPlugin) {
        do {
            let updated = try self.store.setEnabled(!plugin.manifest.enabled, name: plugin.manifest.name)
            self.reload(statusText: updated.manifest.enabled ? "Плагин «\(updated.manifest.name)» включён." : "Плагин «\(updated.manifest.name)» выключен.")
        } catch {
            self.reload(statusText: "Не удалось изменить плагин.")
        }
    }

    func deletePlugin(_ plugin: StoredPlugin) {
        let name = plugin.manifest.name
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try self?.store.deletePlugin(name: name)
                let text = "Плагин «\(name)» удалён."
                DispatchQueue.main.async {
                    self?.reload(statusText: text)
                }
            } catch {
                DispatchQueue.main.async {
                    self?.reload(statusText: "Не удалось удалить плагин.")
                }
            }
        }
    }

    func importPicked(_ urls: [URL]) {
        guard let url = urls.first, !self.state.isImporting else {
            return
        }
        self.state.isImporting = true
        self.state.statusText = "Добавление…"
        self.statePromise.set(self.state)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else {
                return
            }
            let scoped = url.startAccessingSecurityScopedResource()
            let result: Result<StoredPlugin, Error>
            do {
                result = .success(try self.store.importPlugin(from: url))
            } catch {
                result = .failure(error)
            }
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self else {
                    return
                }
                self.state.isImporting = false
                switch result {
                case let .success(plugin):
                    self.reload(statusText: "Плагин «\(plugin.manifest.name)» добавлен.")
                case let .failure(error):
                    self.reload(statusText: self.importErrorText(error))
                }
            }
        }
    }

    private func importErrorText(_ error: Error) -> String {
        if let storeError = error as? PluginStoreError {
            switch storeError {
            case .duplicateName:
                return "Плагин с таким именем уже установлен."
            case .tooManyPlugins:
                return "Установлено максимум плагинов (64)."
            case .pluginNotFound:
                return "Плагин не найден."
            }
        }
        if let validationError = error as? PluginValidationError {
            switch validationError {
            case .oversizedFile:
                return "Файл слишком большой (максимум 64 КБ)."
            case .invalidManifest:
                return "Неверный формат файла плагина."
            case .duplicateName:
                return "Плагин с таким именем уже установлен."
            case .tooManyPlugins:
                return "Установлено максимум плагинов (64)."
            case .reentrantDispatch:
                return "Не удалось добавить плагин."
            }
        }
        if error is DecodingError {
            return "Неверный формат файла плагина."
        }
        return "Не удалось добавить плагин."
    }
}

public func wleGramPluginsController(context: AccountContext) -> ViewController {
    let directory = URL(fileURLWithPath: context.account.basePath)
        .appendingPathComponent("wlegram", isDirectory: true)
        .appendingPathComponent("plugins", isDirectory: true)
    let arguments = WleGramPluginsArguments(store: PluginStore(directory: directory))

    let signal = combineLatest(context.sharedContext.presentationData, arguments.statePromise.get())
    |> deliverOnMainQueue
    |> map { presentationData, state -> (ItemListControllerState, (ItemListNodeState, Any)) in
        arguments.state = state
        var entries: [WleGramPluginsEntry] = [.importButton]
        if state.statusText != nil {
            entries.append(.statusText)
        }
        entries.append(.header)
        if state.plugins.isEmpty {
            entries.append(.empty)
        } else {
            for (index, plugin) in state.plugins.enumerated() {
                entries.append(.plugin(index: index, plugin: plugin))
            }
        }
        let controllerState = ItemListControllerState(
            presentationData: ItemListPresentationData(presentationData),
            title: .text("Плагины"),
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
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.json], asCopy: true)
        let delegate = WleGramPluginPickerDelegate { [weak arguments] urls in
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
