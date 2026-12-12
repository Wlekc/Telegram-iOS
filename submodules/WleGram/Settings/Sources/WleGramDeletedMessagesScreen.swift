import Foundation
import Display
import AccountContext
import ItemListUI
import PresentationDataUtils
import SwiftSignalKit
import TelegramPresentationData
import WleGramDeletedMessages

private enum WleGramDeletedMessagesEntry: ItemListNodeEntry {
    case header
    case empty
    case record(index: Int, record: DeletedMessageRecord)
    case clearButton

    var section: ItemListSectionId {
        return 0
    }

    var stableId: Int64 {
        switch self {
        case .header: return 0
        case .empty: return 1
        case .clearButton: return 2
        case let .record(index, _): return 100 + Int64(index)
        }
    }

    static func < (lhs: WleGramDeletedMessagesEntry, rhs: WleGramDeletedMessagesEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        switch self {
        case .header:
            return ItemListSectionHeaderItem(presentationData: presentationData, text: "УДАЛЁННЫЕ СООБЩЕНИЯ", sectionId: self.section)
        case .empty:
            return ItemListTextItem(
                presentationData: presentationData,
                text: .plain("Пока нет удалённых сообщений. Кэш записывает входящие сообщения, полученные этим клиентом, и помечает их после удаления. Сообщение, удалённое до получения клиентом, восстановить нельзя."),
                sectionId: self.section
            )
        case let .record(_, record):
            let arguments = arguments as! WleGramDeletedMessagesArguments
            _ = arguments
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            let dateText = formatter.string(from: Date(timeIntervalSince1970: TimeInterval(record.timestamp)))
            var lines = ["\(record.peerTitle) — \(record.authorTitle)", dateText]
            if !record.text.isEmpty {
                lines.append(record.text)
            }
            if !record.mediaKinds.isEmpty {
                lines.append(record.mediaKinds.joined(separator: ", "))
            }
            return ItemListTextItem(
                presentationData: presentationData,
                text: .plain(lines.joined(separator: "\n")),
                sectionId: self.section
            )
        case .clearButton:
            let arguments = arguments as! WleGramDeletedMessagesArguments
            return ItemListActionItem(
                presentationData: presentationData, systemStyle: .glass,
                title: "Очистить удалённые", kind: .destructive, alignment: .center,
                sectionId: self.section, style: .blocks,
                action: { arguments.clearDeleted?() }
            )
        }
    }
}

private final class WleGramDeletedMessagesArguments {
    let store: DeletedMessageStore
    let refreshPromise = ValuePromise<Int>(0, ignoreRepeated: true)
    var refreshCount = 0
    var clearDeleted: (() -> Void)?

    init(store: DeletedMessageStore) {
        self.store = store
    }
}

public func wleGramDeletedMessagesController(context: AccountContext) -> ViewController {
    let directory = URL(fileURLWithPath: context.account.basePath).appendingPathComponent("wlegram", isDirectory: true)
    let arguments = WleGramDeletedMessagesArguments(store: DeletedMessageStore(directory: directory))
    arguments.clearDeleted = { [weak arguments] in
        guard let arguments = arguments else {
            return
        }
        arguments.store.clearDeleted()
        arguments.refreshCount += 1
        arguments.refreshPromise.set(arguments.refreshCount)
    }
    let signal = combineLatest(context.sharedContext.presentationData, arguments.refreshPromise.get())
    |> deliverOnMainQueue
    |> map { presentationData, _ -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let records = arguments.store.deletedRecords()
        var entries: [WleGramDeletedMessagesEntry] = [.header]
        if records.isEmpty {
            entries.append(.empty)
        } else {
            for (index, record) in records.enumerated() {
                entries.append(.record(index: index, record: record))
            }
            entries.append(.clearButton)
        }
        let controllerState = ItemListControllerState(
            presentationData: ItemListPresentationData(presentationData),
            title: .text("Удалённые сообщения"),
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
    return ItemListController(context: context, state: signal)
}
