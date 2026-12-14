import Foundation

/// One auto-reply rule: when an incoming message in a matching chat contains
/// any of the keywords, reply with `replyText` at most once per cooldown.
/// Empty `chatIds` means every chat; empty `keywords` means every message.
public struct AutoReplyRule: Codable, Equatable {
    public var id: String
    public var enabled: Bool
    /// Serialized internal peer ids; empty = all chats.
    public var chatIds: [Int64]
    /// Case-insensitive substrings; empty = any text.
    public var keywords: [String]
    public var replyText: String
    public var cooldownSeconds: Int32
    /// Higher runs first; ties break by id for determinism.
    public var priority: Int

    public init(id: String, enabled: Bool = true, chatIds: [Int64] = [], keywords: [String] = [], replyText: String, cooldownSeconds: Int32 = 60, priority: Int = 0) {
        self.id = id
        self.enabled = enabled
        self.chatIds = chatIds
        self.keywords = keywords
        self.replyText = replyText
        self.cooldownSeconds = cooldownSeconds
        self.priority = priority
    }
}

public struct AutoReplyMessage: Equatable {
    public var peerId: Int64
    public var authorId: Int64
    public var accountPeerId: Int64
    public var text: String
    public var timestamp: Int32
    public var isOutgoing: Bool

    public init(peerId: Int64, authorId: Int64, accountPeerId: Int64, text: String, timestamp: Int32, isOutgoing: Bool) {
        self.peerId = peerId
        self.authorId = authorId
        self.accountPeerId = accountPeerId
        self.text = text
        self.timestamp = timestamp
        self.isOutgoing = isOutgoing
    }
}

public struct AutoReplyAction: Equatable {
    public var ruleId: String
    public var peerId: Int64
    public var replyText: String

    public init(ruleId: String, peerId: Int64, replyText: String) {
        self.ruleId = ruleId
        self.peerId = peerId
        self.replyText = replyText
    }
}

/// Pure rule evaluation for the auto-responder. Loop safety is structural:
/// outgoing messages never match, a message whose text equals a rule's reply
/// never re-triggers that rule, and at most one rule fires per message.
public enum AutoReplyEngine {
    public static func evaluate(message: AutoReplyMessage, rules: [AutoReplyRule], lastFiredAt: [String: Int32]) -> AutoReplyAction? {
        guard !message.isOutgoing, message.authorId != message.accountPeerId else {
            return nil
        }
        let ordered = rules
            .filter { $0.enabled }
            .sorted {
                if $0.priority != $1.priority {
                    return $0.priority > $1.priority
                }
                return $0.id < $1.id
            }
        for rule in ordered {
            if !rule.chatIds.isEmpty, !rule.chatIds.contains(message.peerId) {
                continue
            }
            if rule.replyText.isEmpty || message.text == rule.replyText {
                continue
            }
            if !rule.keywords.isEmpty {
                let text = message.text.lowercased()
                let matched = rule.keywords.contains { keyword in
                    !keyword.isEmpty && text.contains(keyword.lowercased())
                }
                if !matched {
                    continue
                }
            }
            if let last = lastFiredAt[rule.id], message.timestamp - last < rule.cooldownSeconds {
                continue
            }
            return AutoReplyAction(ruleId: rule.id, peerId: message.peerId, replyText: rule.replyText)
        }
        return nil
    }
}
