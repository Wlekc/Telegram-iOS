import Foundation
import XCTest
@testable import TelegramCore

final class WleGramConfigurationTests: XCTestCase {
    func testRoundTrip() throws {
        let settings = WleGramAccountSettings(hideTyping: true, excludedChatIds: [1, 2], hideOnline: true)
        XCTAssertEqual(try WleGramConfiguration.decode(WleGramConfiguration.encode(settings)), settings)
    }

    func testMissingFlagsUseSafeDefaults() throws {
        let data = Data("{\"version\":1,\"ghostMode\":{}}".utf8)
        XCTAssertEqual(try WleGramConfiguration.decode(data), .defaultSettings)
    }

    func testRejectsUnsupportedVersionAndMalformedInput() {
        for text in ["{}", "[]", "broken", "{\"version\":2,\"ghostMode\":{}}", "{\"version\":1,\"ghostMode\":{\"hideOnline\":\"yes\"}}"] {
            XCTAssertThrowsError(try WleGramConfiguration.decode(Data(text.utf8)))
        }
    }

    func testRejectsOversizedInput() {
        XCTAssertThrowsError(try WleGramConfiguration.decode(Data(repeating: 32, count: 65_537)))
    }

    func testRejectsDuplicateExceptionsOnBothPaths() {
        let settings = WleGramAccountSettings(hideTyping: true, excludedChatIds: [1, 1])
        XCTAssertThrowsError(try WleGramConfiguration.encode(settings))
        let data = Data("{\"version\":1,\"ghostMode\":{\"excludedChatIds\":[1,1]}}".utf8)
        XCTAssertThrowsError(try WleGramConfiguration.decode(data))
    }

    func testExceptionLimit() throws {
        let allowed = WleGramAccountSettings(hideTyping: false, excludedChatIds: Array(Int64(1)...Int64(256)))
        XCTAssertEqual(try WleGramConfiguration.decode(WleGramConfiguration.encode(allowed)), allowed)
        let rejected = WleGramAccountSettings(hideTyping: false, excludedChatIds: Array(Int64(1)...Int64(257)))
        XCTAssertThrowsError(try WleGramConfiguration.encode(rejected))
        let data = try JSONSerialization.data(withJSONObject: ["version": 1, "ghostMode": ["excludedChatIds": Array(1...257)]])
        XCTAssertThrowsError(try WleGramConfiguration.decode(data))
    }
}
