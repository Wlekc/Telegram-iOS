import Foundation
import UIKit
import Display
import UniformTypeIdentifiers
import TelegramCore
import AccountContext
import SwiftSignalKit

final class WleGramConfigurationFiles: NSObject, UIDocumentPickerDelegate {
    let status = ValuePromise<String>("Конфиг содержит только настройки «Призрака» и исключения чатов. Импорт заменяет их для текущего аккаунта.", ignoreRepeated: true)
    private(set) var isBusy = false
    private let context: AccountContext
    private let disposable = MetaDisposable()
    private var exportDirectory: URL?
    private var isExporting = false

    init(context: AccountContext) {
        self.context = context
    }

    deinit {
        self.disposable.dispose()
        self.cleanExport()
    }

    func presentImport(from controller: ViewController) {
        guard !self.isBusy else { return }
        self.isBusy = true
        self.isExporting = false
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.json], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        self.present(picker, from: controller)
    }

    func presentExport(from controller: ViewController) {
        guard !self.isBusy else { return }
        self.isBusy = true
        self.status.set("Подготовка конфига…")
        self.disposable.set((wleGramAccountSettings(postbox: self.context.account.postbox)
        |> take(1)
        |> deliverOnMainQueue).start(next: { [weak self, weak controller] settings in
            guard let self = self else { return }
            guard let controller = controller else {
                self.isBusy = false
                return
            }
            do {
                let data = try WleGramConfiguration.encode(settings)
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WleGram-config-" + UUID().uuidString, isDirectory: true)
                self.exportDirectory = directory
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appendingPathComponent("WleGram-ghost.json")
                try data.write(to: url, options: [.atomic, .completeFileProtection])
                let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
                picker.delegate = self
                self.isExporting = true
                self.present(picker, from: controller)
            } catch {
                self.finish("Не удалось подготовить конфиг. Настройки не изменены.")
            }
        }))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        self.finish("Операция отменена. Настройки не изменены.")
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if self.isExporting {
            self.finish("Конфиг экспортирован. Он может содержать идентификаторы исключённых чатов — не публикуйте его.")
            return
        }
        guard let url = urls.first else {
            self.finish("Файл не выбран. Настройки не изменены.")
            return
        }
        self.status.set("Проверка конфига…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            let result: Result<WleGramAccountSettings, Error>
            do {
                result = .success(try WleGramConfiguration.loadFile(at: url))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch result {
                case let .success(settings):
                    self.disposable.set((updateWleGramAccountSettings(postbox: self.context.account.postbox, { _ in settings })
                    |> deliverOnMainQueue).start(completed: { [weak self] in
                        self?.finish("Настройки «Призрака» импортированы для текущего аккаунта.")
                    }))
                case let .failure(error):
                    self.finish(self.errorText(error))
                }
            }
        }
    }

    private func present(_ picker: UIDocumentPickerViewController, from controller: ViewController) {
        if let popover = picker.popoverPresentationController {
            popover.sourceView = controller.view
            popover.sourceRect = CGRect(x: controller.view.bounds.midX, y: controller.view.bounds.midY, width: 1, height: 1)
        }
        controller.present(picker, animated: true)
    }

    private func finish(_ message: String) {
        self.cleanExport()
        self.isBusy = false
        self.isExporting = false
        self.status.set(message)
    }

    private func cleanExport() {
        if let directory = self.exportDirectory {
            try? FileManager.default.removeItem(at: directory)
            self.exportDirectory = nil
        }
    }

    private func errorText(_ error: Error) -> String {
        let reason: String
        switch error {
        case WleGramConfigurationError.oversizedFile:
            reason = "Размер файла превышает 64 КиБ."
        case WleGramConfigurationError.unsupportedVersion:
            reason = "Версия конфига не поддерживается."
        case WleGramConfigurationError.tooManyExceptions:
            reason = "В конфиге больше 256 исключений."
        case WleGramConfigurationError.duplicateExceptions:
            reason = "В конфиге повторяются исключения чатов."
        case is DecodingError:
            reason = "Неверный формат JSON или тип поля."
        default:
            reason = "Не удалось прочитать выбранный файл."
        }
        return reason + " Настройки не изменены."
    }
}
