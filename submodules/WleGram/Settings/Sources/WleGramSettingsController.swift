import Foundation
import Display
import AccountContext
import ItemListUI
import PresentationDataUtils
import SwiftSignalKit
import TelegramPresentationData
import VoiceStudioTelegramIntegration

private enum WleGramSettingsEntry: Int64, ItemListNodeEntry {
    case header
    case voiceStudio
    case developmentInfo

    var section: ItemListSectionId {
        return 0
    }

    var stableId: Int64 {
        return self.rawValue
    }

    static func < (lhs: WleGramSettingsEntry, rhs: WleGramSettingsEntry) -> Bool {
        return lhs.rawValue < rhs.rawValue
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
        case .developmentInfo:
            return ItemListTextItem(
                presentationData: presentationData,
                text: .plain("Здесь собраны функции WleGram. Режим «Призрак», плагины и автоматизация находятся в разработке и пока не включены."),
                sectionId: self.section
            )
        }
    }
}

private final class WleGramSettingsArguments {
    var openVoiceStudio: (() -> Void)?
}

public func wleGramSettingsController(context: AccountContext) -> ViewController {
    let arguments = WleGramSettingsArguments()
    let signal = context.sharedContext.presentationData
    |> deliverOnMainQueue
    |> map { presentationData -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let controllerState = ItemListControllerState(
            presentationData: ItemListPresentationData(presentationData),
            title: .text("WleGram"),
            leftNavigationButton: nil,
            rightNavigationButton: nil,
            backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back)
        )
        let listState = ItemListNodeState(
            presentationData: ItemListPresentationData(presentationData),
            entries: [WleGramSettingsEntry.header, .voiceStudio, .developmentInfo],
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
