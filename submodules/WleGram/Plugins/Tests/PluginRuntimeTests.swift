import Foundation
import XCTest
@testable import WleGramPlugins

final class PluginRuntimeTests: XCTestCase {
    private func manifest(name: String = "example", priority: Int = 0, enabled: Bool = true) throws -> Data {
        return try JSONSerialization.data(withJSONObject: [
            "name": name, "version": 1, "author": "WleGram", "enabled": enabled,
            "priority": priority, "events": ["message_new"],
            "actions": [["type": "log", "text": "Received an event"]]
        ])
    }

    func testDecodeAndRoundTrip() throws {
        let plugin = try PluginLoader.decode(self.manifest())
        XCTAssertEqual(plugin.name, "example")
        XCTAssertEqual(try PluginLoader.decode(JSONEncoder().encode(plugin)), plugin)
    }

    func testRejectInvalidAndOversizedFiles() throws {
        XCTAssertThrowsError(try PluginLoader.decode(Data("{}".utf8)))
        XCTAssertThrowsError(try PluginLoader.decode(Data(repeating: 32, count: 65_537)))
        XCTAssertThrowsError(try PluginLoader.decode(self.manifest(name: " ")))
        XCTAssertThrowsError(try PluginLoader.decode(self.manifest(priority: 1001)))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: self.manifest()) as? [String: Any])
        json["actions"] = [["type": "send_message", "text": "unsafe"]]
        XCTAssertThrowsError(try PluginLoader.decode(JSONSerialization.data(withJSONObject: json)))
        json["events"] = ["unknown"]
        XCTAssertThrowsError(try PluginLoader.decode(JSONSerialization.data(withJSONObject: json)))
    }

    func testOrderIsolationAndReentrancy() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var files: [URL] = []
        for (name, priority, enabled) in [("b", 5, true), ("a", 5, true), ("disabled", 10, false), ("last", 0, true)] {
            let url = directory.appendingPathComponent(name + ".json")
            try self.manifest(name: name, priority: priority, enabled: enabled).write(to: url)
            files.append(url)
        }
        let bad = directory.appendingPathComponent("bad.json")
        try Data("broken".utf8).write(to: bad)
        files.append(bad)
        let runtime = PluginRuntime()
        var fileErrors = 0
        try runtime.replace(files: files, onError: { _, _ in fileErrors += 1 })
        XCTAssertEqual(fileErrors, 1)
        var order: [String] = []
        var errors: [String] = []
        try runtime.dispatch(.messageNew, handler: { name, _ in
            order.append(name)
            XCTAssertThrowsError(try runtime.dispatch(.messageNew, handler: { _, _ in }, onError: { _, _ in }))
            if name == "a" { throw PluginValidationError.invalidManifest }
        }, onError: { name, _ in errors.append(name) })
        XCTAssertEqual(order, ["a", "b", "last"])
        XCTAssertEqual(errors, ["a"])
        try runtime.dispatch(.chatUpdated, handler: { _, _ in XCTFail("Wrong event") }, onError: { _, _ in XCTFail("Unexpected error") })
    }
}
