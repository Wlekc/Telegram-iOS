import Foundation
import XCTest
@testable import WleGramLogging

final class WleGramLoggerTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        self.directory = FileManager.default.temporaryDirectory.appendingPathComponent("WleGramLoggerTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.directory)
    }

    func testWritesParseableJSONLines() {
        let logger = WleGramLogger(directory: self.directory)
        logger.info("voice", "started")
        logger.error("voice", "failed")
        logger.flush()
        let entries = logger.readEntries()
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries.first?.level, "info")
        XCTAssertEqual(entries.first?.category, "voice")
        XCTAssertEqual(entries.last?.level, "error")
        XCTAssertGreaterThan(entries.first?.timestamp ?? 0, 0)
    }

    func testRotationBoundsTotalSize() {
        let logger = WleGramLogger(directory: self.directory, maximumBytes: 4096)
        for index in 0 ..< 200 {
            logger.info("test", "message number \(index) with some padding padding")
        }
        logger.flush()
        let total = try! FileManager.default.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: [.fileSizeKey])
            .compactMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
            .reduce(0, +)
        XCTAssertLessThan(total, 4096 * 2 + 8192)
        XCTAssertFalse(logger.readEntries().isEmpty)
    }

    func testConcurrentWritesAllLand() {
        let logger = WleGramLogger(directory: self.directory)
        let group = DispatchGroup()
        for thread in 0 ..< 4 {
            DispatchQueue.global().async(group: group) {
                for index in 0 ..< 25 {
                    logger.info("t\(thread)", "line \(index)")
                }
            }
        }
        group.wait()
        logger.flush()
        XCTAssertEqual(logger.readEntries().count, 100)
    }

    func testClearRemovesEverything() {
        let logger = WleGramLogger(directory: self.directory)
        logger.info("test", "gone soon")
        logger.flush()
        logger.clear()
        XCTAssertTrue(logger.readEntries().isEmpty)
    }

    func testLongMessagesAreTruncated() {
        let logger = WleGramLogger(directory: self.directory)
        logger.info("test", String(repeating: "x", count: 5000))
        logger.flush()
        XCTAssertLessThanOrEqual(logger.readEntries().first?.message.count ?? Int.max, 2000)
    }
}
