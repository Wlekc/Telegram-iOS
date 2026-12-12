import Foundation
import Display
import AccountContext
import ItemListUI
import PresentationDataUtils
import SwiftSignalKit
import TelegramPresentationData
import TelegramCore
import VoiceStudioTelegramIntegration

private enum WleGramSettingsEntry: ItemListNodeEntry {
    case header
    case voiceStudio
    case hideTyping(Bool)
    case hideOnline(Bool)
    case hideReads(Bool)
    case developmentInfo
    case importConfiguration
    case exportConfiguration
    case configurationStatus(String)

    var section: ItemListSectionId {
        return 0
    }

    var stableId: Int64 {
        switch self {
        case .header: return 0
        case .voiceStudio: return 1
        case .hideTyping: return 2
        case .hideOnline: return 3
        case .hideReads: return 4
        case .developmentInfo: return 5
        case .importConfiguration: return 6
        case .exportConfiguration: return 7
        case .configurationStatus: return 8
        }
    }

    static func < (lhs: WleGramSettingsEntry, rhs: WleGramSettingsEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        switch self {
        case .header:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "WLEGRAM", sectionId: self.section)
        case .voiceStudio:
            let arguments = arguments as! WleGramSettingsArguments
            return ItemListDisclosureItem(
                presentationData: presentationData, systemStyle: .glass,
                title: "Voice Studio", label: "",
                sectionId: self.section, style: .blocks,
                action: { arguments.openVoiceStudio?() }
            )
        case let .hideTyping(value):
            let arguments = arguments as! WleGramSettingsArguments
            return ItemListSwitchItem(
                presentationData: presentationData, systemStyle: .glass,
                title: "Скрывать «печатает» и запись", value: value,
                sectionId: self.section, style: .blocks,
                updated: { arguments.updateHideTyping?($0) }
            )
        case let .hideOnline(value):
            let arguments = arguments as! WleGramSettingsArguments
            return ItemListSwitchItem(
                presentationData: presentationData, systemStyle: .glass,
                title: "Не отправлять статус «онлайн»", value: value,
                sectionId: self.section, style: .blocks,
                updated: { arguments.updateHideOnline?($0) }
            )
        case let .hideReads(value):
            let arguments = arguments as! WleGramSettingsArguments
            return ItemListSwitchItem(
                presentationData: presentationData, systemStyle: .glass,
                title: "Не отмечать сообщения прочитанными", value: value,
                sectionId: self.section, style: .blocks,
                updated: { arguments.updateHideReads?($0) }
            )
        case .importConfiguration, .exportConfiguration:
            let arguments = arguments as! WleGramSettingsArguments
            let importing = self == .importConfiguration
            return ItemListActionItem(
                presentationData: presentationData, systemStyle: .glass,
                title: importing ? "Импортировать настройки из JSON" : "Экспортировать настройки в JSON",
                kind: .generic, alignment: .center,
                sectionId: self.section, style: .blocks,
                action: {
                    if importing { arguments.importConfiguration?() } else { arguments.exportConfiguration?() }
                }
            )
        case let .configurationStatus(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case .developmentInfo:
            return ItemListTextItem(
                presentationData: presentationData,
                text: .plain("Настройки действуют для этого аккаунта. Прочитанные сообщения остаются непрочитанными на этом устройстве и у собеседника, пока скрытие не выключено. Уже отправленные отметки не отменяются. Статус «онлайн» всё равно может показать отправка сообщения, а другие устройства работают независимо."),
                sectionId: self.section
            )
        }
    }
}

private final class WleGramSettingsArguments {
    var openVoiceStudio: (() -> Void)?
    var updateHideTyping: ((Bool) -> Void)?
    var updateHideOnline: ((Bool) -> Void)?
    var updateHideReads: ((Bool) -> Void)?
    var importConfiguration: (() -> Void)?
    var exportConfiguration: (() -> Void)?
    let configurationFiles: WleGramConfigurationFiles
    let updateDisposable = MetaDisposable()

    init(context: AccountContext) {
        self.configurationFiles = WleGramConfigurationFiles(context: context)
    }

    deinit {
        self.updateDisposable.dispose()
    }
}

public func wleGramSettingsController(context: AccountContext) -> ViewController {
    let arguments = WleGramSettingsArguments(context: context)
    arguments.updateHideTyping = { [weak arguments] value in
        arguments?.updateDisposable.set(updateWleGramAccountSettings(postbox: context.account.postbox, { settings in
            var settings = settings
            settings.hideTyping = value
            return settings
        }).start())
    }
    arguments.updateHideOnline = { [weak arguments] value in
        arguments?.updateDisposable.set(updateWleGramAccountSettings(postbox: context.account.postbox, { settings in
            var settings = settings
            settings.hideOnline = value
            return settings
        }).start())
    }
    arguments.updateHideReads = { [weak arguments] value in
        arguments?.updateDisposable.set(updateWleGramAccountSettings(postbox: context.account.postbox, { settings in
            var settings = settings
            settings.hideReads = value
            return settings
        }).start())
    }
    let signal = combineLatest(context.sharedContext.presentationData, wleGramAccountSettings(postbox: context.account.postbox), arguments.configurationFiles.status.get())
    |> deliverOnMainQueue
    |> map { presentationData, settings, status -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let controllerState = ItemListControllerState(
            presentationData: ItemListPresentationData(presentationData),
            title: .text("WleGram"),
            leftNavigationButton: nil,
            rightNavigationButton: nil,
            backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
        )
        let listState = ItemListNodeState(
            presentationData: ItemListPresentationData(presentationData),
            entries: [WleGramSettingsEntry.header, .voiceStudio, .hideTyping(settings.hideTyping), .hideOnline(settings.hideOnline), .hideReads(settings.hideReads), .developmentInfo, .importConfiguration, .exportConfiguration, .configurationStatus(status)],
            style: .blocks
        )
        return (controllerState, (listState, arguments))
    }
    let controller = ItemListController(context: context, state: signal)
    arguments.openVoiceStudio = { [weak controller] in
        (controller?.navigationController as? NavigationController)?.pushViewController(
            VoiceStudio.shared.makeSettingsScreen(context: context)
        )
    }
    arguments.importConfiguration = { [weak controller, weak arguments] in
        guard let controller = controller else { return }
        arguments?.configurationFiles.presentImport(from: controller)
    }
    arguments.exportConfiguration = { [weak controller, weak arguments] in
        guard let controller = controller else { return }
        arguments?.configurationFiles.presentExport(from: controller)
    }
    return controller
}
