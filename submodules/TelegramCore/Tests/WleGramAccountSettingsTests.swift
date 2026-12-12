import Foundation
import XCTest
import Postbox
@testable import TelegramCore

final class WleGramAccountSettingsTests: XCTestCase {
    func testDefaultsDoNotSuppressActivity() {
        XCTAssertFalse(WleGramAccountSettings.defaultSettings.suppressesTyping(in: PeerId(1)))
        XCTAssertFalse(WleGramAccountSettings.defaultSettings.suppressesReads(in: PeerId(1)))
    }

    func testEnabledSettingAndChatException() {
        let excluded = PeerId(1)
        let settings = WleGramAccountSettings(hideTyping: true, excludedChatIds: [excluded.toInt64()])
        XCTAssertFalse(settings.suppressesTyping(in: excluded))
        XCTAssertTrue(settings.suppressesTyping(in: PeerId(2)))
    }

    func testMissingFieldsUseSafeDefaults() throws {
        let settings = try JSONDecoder().decode(WleGramAccountSettings.self, from: Data("{}".utf8))
        XCTAssertEqual(settings, .defaultSettings)
    }

    func testRoundTrip() throws {
        let settings = WleGramAccountSettings(hideTyping: true, excludedChatIds: [PeerId(1).toInt64()])
        let decoded = try JSONDecoder().decode(WleGramAccountSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded, settings)
    }

    func testLegacySettingsKeepOnlineVisible() throws {
        let settings = try JSONDecoder().decode(WleGramAccountSettings.self, from: Data("{\"hideTyping\":true,\"excludedChatIds\":[]}".utf8))
        XCTAssertTrue(settings.hideTyping)
        XCTAssertFalse(settings.hideOnline)
        XCTAssertFalse(settings.hideReads)
    }

    func testEnabledReadSuppressionAndChatException() {
        let excluded = PeerId(1)
        let settings = WleGramAccountSettings(hideTyping: false, excludedChatIds: [excluded.toInt64()], hideReads: true)
        XCTAssertFalse(settings.suppressesReads(in: excluded))
        XCTAssertTrue(settings.suppressesReads(in: PeerId(2)))
        XCTAssertFalse(settings.suppressesTyping(in: PeerId(2)))
    }

    func testOnlineRoundTrip() throws {
        let settings = WleGramAccountSettings(hideTyping: false, excludedChatIds: [], hideOnline: true)
        XCTAssertEqual(try JSONDecoder().decode(WleGramAccountSettings.self, from: JSONEncoder().encode(settings)), settings)
    }

    func testInvalidFlagIsRejected() {
        XCTAssertThrowsError(try JSONDecoder().decode(WleGramAccountSettings.self, from: Data("{\"hideTyping\":\"yes\"}".utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(WleGramAccountSettings.self, from: Data("{\"hideReads\":\"yes\"}".utf8)))
    }
}
