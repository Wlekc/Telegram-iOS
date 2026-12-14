import Foundation
import XCTest
@testable import WleGramAutomation

final class AutoReplyTests: XCTestCase {
    private func message(text: String = "hello", peerId: Int64 = 1, authorId: Int64 = 2, timestamp: Int32 = 1000, outgoing: Bool = false) -> AutoReplyMessage {
        return AutoReplyMessage(peerId: peerId, authorId: authorId, accountPeerId: 42, text: text, timestamp: timestamp, isOutgoing: outgoing)
    }

    private func rule(id: String = "r1", keywords: [String] = [], reply: String = "auto reply", cooldown: Int32 = 60, priority: Int = 0, chats: [Int64] = [], enabled: Bool = true) -> AutoReplyRule {
        return AutoReplyRule(id: id, enabled: enabled, chatIds: chats, keywords: keywords, replyText: reply, cooldownSeconds: cooldown, priority: priority)
    }

    func testMatchesAnyMessageWhenNoKeywords() {
        let action = AutoReplyEngine.evaluate(message: self.message(text: "anything"), rules: [self.rule()], lastFiredAt: [:])
        XCTAssertEqual(action?.replyText, "auto reply")
        XCTAssertEqual(action?.peerId, 1)
    }

    func testKeywordMatchIsCaseInsensitive() {
        let rules = [self.rule(keywords: ["Price"])]
        XCTAssertNotNil(AutoReplyEngine.evaluate(message: self.message(text: "what is the PRICE?"), rules: rules, lastFiredAt: [:]))
        XCTAssertNil(AutoReplyEngine.evaluate(message: self.message(text: "hello"), rules: rules, lastFiredAt: [:]))
    }

    func testChatFilter() {
        let rules = [self.rule(chats: [99])]
        XCTAssertNil(AutoReplyEngine.evaluate(message: self.message(peerId: 1), rules: rules, lastFiredAt: [:]))
        XCTAssertNotNil(AutoReplyEngine.evaluate(message: self.message(peerId: 99), rules: rules, lastFiredAt: [:]))
    }

    func testOutgoingAndSelfNeverMatch() {
        let rules = [self.rule()]
        XCTAssertNil(AutoReplyEngine.evaluate(message: self.message(outgoing: true), rules: rules, lastFiredAt: [:]))
        XCTAssertNil(AutoReplyEngine.evaluate(message: self.message(authorId: 42), rules: rules, lastFiredAt: [:]))
    }

    func testCooldownSuppressesRefire() {
        let rules = [self.rule(cooldown: 60)]
        XCTAssertNil(AutoReplyEngine.evaluate(message: self.message(timestamp: 1059), rules: rules, lastFiredAt: ["r1": 1000]))
        XCTAssertNotNil(AutoReplyEngine.evaluate(message: self.message(timestamp: 1060), rules: rules, lastFiredAt: ["r1": 1000]))
    }

    func testDisabledRuleAndEmptyReplyNeverFire() {
        XCTAssertNil(AutoReplyEngine.evaluate(message: self.message(), rules: [self.rule(enabled: false)], lastFiredAt: [:]))
        XCTAssertNil(AutoReplyEngine.evaluate(message: self.message(), rules: [self.rule(reply: "")], lastFiredAt: [:]))
    }

    func testOwnReplyTextDoesNotRetrigger() {
        let rules = [self.rule(reply: "same")]
        XCTAssertNil(AutoReplyEngine.evaluate(message: self.message(text: "same"), rules: rules, lastFiredAt: [:]))
    }

    func testHighestPriorityWinsAndOnlyOneFires() {
        let rules = [
            self.rule(id: "low", reply: "low", priority: 1),
            self.rule(id: "high", reply: "high", priority: 10)
        ]
        let action = AutoReplyEngine.evaluate(message: self.message(), rules: rules, lastFiredAt: [:])
        XCTAssertEqual(action?.ruleId, "high")
    }

    func testCooldownFallsThroughToNextRule() {
        let rules = [
            self.rule(id: "high", reply: "high", priority: 10, cooldown: 60),
            self.rule(id: "low", reply: "low", priority: 1, cooldown: 60)
        ]
        let action = AutoReplyEngine.evaluate(message: self.message(timestamp: 1010), rules: rules, lastFiredAt: ["high": 1000])
        XCTAssertEqual(action?.ruleId, "low")
    }
}
