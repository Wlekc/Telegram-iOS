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
    case developmentInfo

    var section: ItemListSectionId {
        return 0
    }

    var stableId: Int64 {
        switch self {
        case .header: return 0
        case .voiceStudio: return 1
        case .hideTyping: return 2
        case .hideOnline: return 3
        case .developmentInfo: return 4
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
        case .developmentInfo:
            return ItemListTextItem(
                presentationData: presentationData,
                text: .plain("Скрытие активности действует для этого аккаунта. Статус «онлайн» не отправляется, но Telegram может показать активность после отправки сообщения или прочтения. Другие устройства аккаунта работают независимо. Скрытие прочтения, плагины и автоматизация ещё не подключены."),
                sectionId: self.section
            )
        }
    }
}

private final class WleGramSettingsArguments {
    var openVoiceStudio: (() -> Void)?
    var updateHideTyping: ((Bool) -> Void)?
    var updateHideOnline: ((Bool) -> Void)?
    let updateDisposable = MetaDisposable()

    deinit {
        self.updateDisposable.dispose()
    }
}

public func wleGramSettingsController(context: AccountContext) -> ViewController {
    let arguments = WleGramSettingsArguments()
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
    let signal = combineLatest(context.sharedContext.presentationData, wleGramAccountSettings(postbox: context.account.postbox))
    |> deliverOnMainQueue
    |> map { presentationData, settings -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let controllerState = ItemListControllerState(
            presentationData: ItemListPresentationData(presentationData),
            title: .text("WleGram"),
            leftNavigationButton: nil,
            rightNavigationButton: nil,
            backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
        )
        let listState = ItemListNodeState(
            presentationData: ItemListPresentationData(presentationData),
            entries: [WleGramSettingsEntry.header, .voiceStudio, .hideTyping(settings.hideTyping), .hideOnline(settings.hideOnline), .developmentInfo],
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
    return controller
}
