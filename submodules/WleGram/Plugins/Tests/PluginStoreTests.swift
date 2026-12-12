import Foundation
import XCTest
@testable import WleGramPlugins

final class PluginStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        self.directory = FileManager.default.temporaryDirectory.appendingPathComponent("PluginStoreTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.directory)
    }

    private func manifestData(name: String, priority: Int = 0, enabled: Bool = true) throws -> Data {
        return try JSONSerialization.data(withJSONObject: [
            "name": name, "version": 1, "author": "WleGram", "enabled": enabled,
            "priority": priority, "events": ["message_new"],
            "actions": [["type": "log", "text": "Received an event"]]
        ])
    }

    private func sourceFile(_ name: String, data: Data) throws -> URL {
        let url = self.directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func makeStore() -> PluginStore {
        return PluginStore(directory: self.directory.appendingPathComponent("store", isDirectory: true))
    }

    func testImportListAndRuntimeURLs() throws {
        let store = self.makeStore()
        let source = try self.sourceFile("hello.json", data: self.manifestData(name: "hello"))
        let stored = try store.importPlugin(from: source)
        XCTAssertEqual(stored.fileName, "hello.json")
        XCTAssertEqual(store.listPlugins().plugins, [stored])
        XCTAssertEqual(store.pluginURLs(), [store.directory.appendingPathComponent("hello.json")])
    }

    func testImportSanitizesFileNameAndAvoidsCollisions() throws {
        let store = self.makeStore()
        let first = try store.importPlugin(from: self.sourceFile("my plugin?.json", data: self.manifestData(name: "one")))
        XCTAssertEqual(first.fileName, "my-plugin.json")
        let second = try store.importPlugin(from: self.sourceFile("my plugin?.json", data: self.manifestData(name: "two")))
        XCTAssertEqual(second.fileName, "my-plugin-2.json")
    }

    func testInvalidImportLeavesStoreUnchanged() throws {
        let store = self.makeStore()
        XCTAssertThrowsError(try store.importPlugin(from: self.sourceFile("bad.json", data: Data("{}".utf8))))
        XCTAssertThrowsError(try store.importPlugin(from: self.sourceFile("big.json", data: Data(repeating: 32, count: 65_537))))
        XCTAssertTrue(store.listPlugins().plugins.isEmpty)
    }

    func testDuplicateNameRejected() throws {
        let store = self.makeStore()
        _ = try store.importPlugin(from: self.sourceFile("a.json", data: self.manifestData(name: "same")))
        XCTAssertThrowsError(try store.importPlugin(from: self.sourceFile("b.json", data: self.manifestData(name: "same")))) { error in
            XCTAssertEqual(error as? PluginStoreError, .duplicateName)
        }
        XCTAssertEqual(store.listPlugins().plugins.count, 1)
    }

    func testEnableDisablePersistsAndDeleteRemoves() throws {
        let store = self.makeStore()
        _ = try store.importPlugin(from: self.sourceFile("toggle.json", data: self.manifestData(name: "toggle")))
        let disabled = try store.setEnabled(false, name: "toggle")
        XCTAssertFalse(disabled.manifest.enabled)
        XCTAssertEqual(store.listPlugins().plugins.first?.manifest.enabled, false)

        let runtime = PluginRuntime()
        try runtime.replace(files: store.pluginURLs(), onError: { _, _ in XCTFail("Unexpected load error") })
        var calls = 0
        try runtime.dispatch(.messageNew, handler: { _, _ in calls += 1 }, onError: { _, _ in XCTFail("Unexpected dispatch error") })
        XCTAssertEqual(calls, 0)

        try store.deletePlugin(name: "toggle")
        XCTAssertTrue(store.listPlugins().plugins.isEmpty)
        XCTAssertThrowsError(try store.deletePlugin(name: "toggle")) { error in
            XCTAssertEqual(error as? PluginStoreError, .pluginNotFound)
        }
        XCTAssertThrowsError(try store.setEnabled(true, name: "toggle")) { error in
            XCTAssertEqual(error as? PluginStoreError, .pluginNotFound)
        }
    }

    func testListSkipsBrokenFilesAndSortsByPriority() throws {
        let store = self.makeStore()
        try store.ensureDirectory()
        try self.manifestData(name: "low", priority: -1).write(to: store.directory.appendingPathComponent("low.json"))
        try self.manifestData(name: "high", priority: 10).write(to: store.directory.appendingPathComponent("high.json"))
        try Data("broken".utf8).write(to: store.directory.appendingPathComponent("broken.json"))
        let result = store.listPlugins()
        XCTAssertEqual(result.plugins.map { $0.manifest.name }, ["high", "low"])
        XCTAssertEqual(result.failures.map { $0.fileName }, ["broken.json"])
    }

    func testTooManyPluginsRejected() throws {
        let store = self.makeStore()
        try store.ensureDirectory()
        for index in 0 ..< 64 {
            try self.manifestData(name: "plugin-\(index)").write(to: store.directory.appendingPathComponent("p\(index).json"))
        }
        let source = try self.sourceFile("extra.json", data: self.manifestData(name: "extra"))
        XCTAssertThrowsError(try store.importPlugin(from: source)) { error in
            XCTAssertEqual(error as? PluginStoreError, .tooManyPlugins)
        }
    }
}
