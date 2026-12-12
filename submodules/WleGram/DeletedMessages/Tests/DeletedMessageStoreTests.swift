import Foundation
import XCTest
@testable import WleGramDeletedMessages

final class DeletedMessageStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        self.directory = FileManager.default.temporaryDirectory.appendingPathComponent("DeletedMessageStoreTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.directory)
    }

    private func record(id: Int32, text: String = "hello", timestamp: Int32 = 100) -> DeletedMessageRecord {
        return DeletedMessageRecord(peerId: 42, peerTitle: "Chat", authorTitle: "Author", namespace: 0, messageId: id, timestamp: timestamp, text: text, mediaKinds: [])
    }

    func testRecordThenMarkDeletedByKey() {
        let store = DeletedMessageStore(directory: self.directory)
        store.recordIncoming([self.record(id: 1), self.record(id: 2, text: "second", timestamp: 200)])
        XCTAssertTrue(store.deletedRecords().isEmpty)
        store.markDeleted(keys: [DeletedMessageKey(peerId: 42, namespace: 0, messageId: 2)], at: 300)
        let deleted = store.deletedRecords()
        XCTAssertEqual(deleted.count, 1)
        XCTAssertEqual(deleted.first?.text, "second")
        XCTAssertEqual(deleted.first?.deletedAt, 300)
    }

    func testMarkDeletedGlobalId() {
        let store = DeletedMessageStore(directory: self.directory)
        store.recordIncoming([self.record(id: 7)])
        store.markDeletedGlobalIds([7], at: 400)
        XCTAssertEqual(store.deletedRecords().first?.messageId, 7)
    }

    func testPersistenceAcrossInstances() {
        let first = DeletedMessageStore(directory: self.directory)
        first.recordIncoming([self.record(id: 3)])
        first.markDeleted(keys: [DeletedMessageKey(peerId: 42, namespace: 0, messageId: 3)], at: 500)
        let second = DeletedMessageStore(directory: self.directory)
        XCTAssertEqual(second.deletedRecords().count, 1)
        XCTAssertEqual(second.deletedRecords().first?.deletedAt, 500)
    }

    func testUpsertDoesNotDuplicate() {
        let store = DeletedMessageStore(directory: self.directory)
        store.recordIncoming([self.record(id: 1, text: "old")])
        store.recordIncoming([self.record(id: 1, text: "new")])
        XCTAssertEqual(store.allRecords().count, 1)
        XCTAssertEqual(store.allRecords().first?.text, "new")
    }

    func testClearDeletedKeepsAliveCache() {
        let store = DeletedMessageStore(directory: self.directory)
        store.recordIncoming([self.record(id: 1), self.record(id: 2, timestamp: 200)])
        store.markDeleted(keys: [DeletedMessageKey(peerId: 42, namespace: 0, messageId: 1)], at: 300)
        store.clearDeleted()
        XCTAssertTrue(store.deletedRecords().isEmpty)
        XCTAssertEqual(store.allRecords().count, 1)
    }

    func testUnknownDeletionIsIgnored() {
        let store = DeletedMessageStore(directory: self.directory)
        store.markDeleted(keys: [DeletedMessageKey(peerId: 1, namespace: 0, messageId: 99)], at: 100)
        XCTAssertTrue(store.allRecords().isEmpty)
    }
}
