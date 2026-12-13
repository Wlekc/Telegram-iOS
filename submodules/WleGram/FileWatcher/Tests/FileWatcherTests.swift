import Foundation
import XCTest
@testable import WleGramFileWatcher

final class FileWatcherTests: XCTestCase {
    private func entry(_ name: String, size: Int64 = 1, modified: Int32 = 100, identity: String = "") -> FileSnapshotEntry {
        return FileSnapshotEntry(name: name, size: size, modifiedTimestamp: modified, identity: identity)
    }

    func testNoChangesNoEvents() {
        let snapshot = [self.entry("a.txt"), self.entry("b.bin", size: 5)]
        XCTAssertEqual(FileWatcherDiff.diff(previous: snapshot, current: snapshot), [])
    }

    func testCreatedModifiedDeleted() {
        let previous = [self.entry("gone.txt"), self.entry("same.txt"), self.entry("changed.txt", size: 1, modified: 100)]
        let current = [self.entry("same.txt"), self.entry("changed.txt", size: 2, modified: 100), self.entry("new.txt")]
        let events = FileWatcherDiff.sorted(FileWatcherDiff.diff(previous: previous, current: current))
        XCTAssertEqual(events, [.created(name: "new.txt"), .modified(name: "changed.txt"), .deleted(name: "gone.txt")])
    }

    func testModifiedByTimestampOnly() {
        let previous = [self.entry("a.txt", size: 10, modified: 100)]
        let current = [self.entry("a.txt", size: 10, modified: 101)]
        XCTAssertEqual(FileWatcherDiff.diff(previous: previous, current: current), [.modified(name: "a.txt")])
    }

    func testMovedByIdentity() {
        let previous = [self.entry("old.txt", identity: "1:42")]
        let current = [self.entry("new.txt", identity: "1:42")]
        XCTAssertEqual(FileWatcherDiff.diff(previous: previous, current: current), [.moved(from: "old.txt", to: "new.txt")])
    }

    func testRenameWithoutIdentityIsDeleteAndCreate() {
        let previous = [self.entry("old.txt")]
        let current = [self.entry("new.txt")]
        let events = FileWatcherDiff.diff(previous: previous, current: current)
        XCTAssertEqual(Set(events.map { "\($0)" }), Set(["created(name: \"new.txt\")", "deleted(name: \"old.txt\")"]))
    }

    func testIgnoredNamesProduceNoEvents() {
        let previous = [self.entry("own.bin", size: 1)]
        let current = [self.entry("own.bin", size: 9), self.entry("theirs.bin", size: 1)]
        let events = FileWatcherDiff.diff(previous: previous, current: current, ignoredNames: ["own.bin"])
        XCTAssertEqual(events, [.created(name: "theirs.bin")])
    }

    func testSnapshotRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FileWatcherTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("hello".utf8).write(to: directory.appendingPathComponent("a.txt"))
        try Data("world!".utf8).write(to: directory.appendingPathComponent("b.txt"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(".hiddenDir", isDirectory: true), withIntermediateDirectories: true)

        let first = FileSnapshot.take(directory: directory)
        XCTAssertEqual(first.map { $0.name }, ["a.txt", "b.txt"])
        XCTAssertEqual(first.first(where: { $0.name == "a.txt" })?.size, 5)
        XCTAssertEqual(FileWatcherDiff.diff(previous: first, current: first), [])

        try Data("hello!".utf8).write(to: directory.appendingPathComponent("a.txt"))
        try FileManager.default.removeItem(at: directory.appendingPathComponent("b.txt"))
        let second = FileSnapshot.take(directory: directory)
        let events = FileWatcherDiff.sorted(FileWatcherDiff.diff(previous: first, current: second))
        XCTAssertEqual(events, [.modified(name: "a.txt"), .deleted(name: "b.txt")])
    }
}
