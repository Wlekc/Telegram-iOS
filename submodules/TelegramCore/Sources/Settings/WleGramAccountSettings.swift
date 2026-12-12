import Foundation
import Postbox
import SwiftSignalKit

public struct WleGramAccountSettings: Codable, Equatable {
    public var hideTyping: Bool
    public var hideOnline: Bool
    public var hideReads: Bool
    public var excludedChatIds: [Int64]

    public static let defaultSettings = WleGramAccountSettings(hideTyping: false, excludedChatIds: [])

    public init(hideTyping: Bool, excludedChatIds: [Int64], hideOnline: Bool = false, hideReads: Bool = false) {
        self.hideTyping = hideTyping
        self.hideOnline = hideOnline
        self.hideReads = hideReads
        self.excludedChatIds = excludedChatIds
    }

    private enum CodingKeys: String, CodingKey {
        case hideTyping
        case hideOnline
        case hideReads
        case excludedChatIds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.hideTyping = try container.decodeIfPresent(Bool.self, forKey: .hideTyping) ?? false
        self.hideOnline = try container.decodeIfPresent(Bool.self, forKey: .hideOnline) ?? false
        self.hideReads = try container.decodeIfPresent(Bool.self, forKey: .hideReads) ?? false
        self.excludedChatIds = try container.decodeIfPresent([Int64].self, forKey: .excludedChatIds) ?? []
    }

    public func suppressesTyping(in peerId: PeerId) -> Bool {
        return self.hideTyping && !self.excludedChatIds.contains(peerId.toInt64())
    }

    public func suppressesReads(in peerId: PeerId) -> Bool {
        return self.hideReads && !self.excludedChatIds.contains(peerId.toInt64())
    }
}

public func wleGramAccountSettings(in transaction: Transaction) -> WleGramAccountSettings {
    return transaction.getPreferencesEntry(key: PreferencesKeys.wleGramSettings)?.get(WleGramAccountSettings.self) ?? .defaultSettings
}

public func wleGramAccountSettings(postbox: Postbox) -> Signal<WleGramAccountSettings, NoError> {
    return postbox.preferencesView(keys: [PreferencesKeys.wleGramSettings])
    |> map { view in
        return view.values[PreferencesKeys.wleGramSettings]?.get(WleGramAccountSettings.self) ?? .defaultSettings
    }
    |> distinctUntilChanged
}

public func updateWleGramAccountSettings(postbox: Postbox, _ update: @escaping (WleGramAccountSettings) -> WleGramAccountSettings) -> Signal<Void, NoError> {
    return postbox.transaction { transaction in
        transaction.updatePreferencesEntry(key: PreferencesKeys.wleGramSettings, { entry in
            return PreferencesEntry(update(entry?.get(WleGramAccountSettings.self) ?? .defaultSettings))
        })
    }
}

public func wleGramAccountSettings(engine: TelegramEngine) -> Signal<WleGramAccountSettings, NoError> {
    return wleGramAccountSettings(postbox: engine.account.postbox)
}

public func updateWleGramAccountSettings(engine: TelegramEngine, _ update: @escaping (WleGramAccountSettings) -> WleGramAccountSettings) -> Signal<Void, NoError> {
    return updateWleGramAccountSettings(postbox: engine.account.postbox, update)
}
