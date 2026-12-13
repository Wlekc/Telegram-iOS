import XCTest
@testable import VoiceStudioModelManager

final class ModelManagerBasicTests: XCTestCase {
    private func manager(limits: ModelManager.Limits = ModelManager.Limits()) -> ModelManager {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("voice-studio-basic-\(UUID().uuidString.lowercased())")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return ModelManager(directory: directory, limits: limits)
    }

    private func tempFile(_ name: String, contents: Data) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: contents)
        return url
    }

    func testImportAndLookupBasicModel() throws {
        let manager = self.manager()
        XCTAssertNil(manager.basicModelURL(for: .hubert))
        let source = self.tempFile("my-hubert-export.onnx", contents: Data(repeating: 7, count: 128))
        let descriptor = try manager.importBasicModel(from: source, kind: .hubert)
        XCTAssertEqual(descriptor.fileName, "hubert.onnx")
        XCTAssertEqual(descriptor.byteSize, 128)
        XCTAssertEqual(manager.basicModelURL(for: .hubert)?.lastPathComponent, "hubert.onnx")
        let lookedUp = manager.basicModelDescriptor(for: .hubert)
        XCTAssertEqual(lookedUp?.kind, descriptor.kind)
        XCTAssertEqual(lookedUp?.fileName, descriptor.fileName)
        XCTAssertEqual(lookedUp?.byteSize, descriptor.byteSize)
    }

    func testReimportReplacesPreviousCopy() throws {
        let manager = self.manager()
        _ = try manager.importBasicModel(from: self.tempFile("a.onnx", contents: Data(count: 10)), kind: .hubert)
        _ = try manager.importBasicModel(from: self.tempFile("b.onnx", contents: Data(count: 20)), kind: .hubert)
        XCTAssertEqual(manager.basicModelDescriptor(for: .hubert)?.byteSize, 20)
    }

    func testImportRejectsWrongExtensionAndOversize() throws {
        let manager = self.manager()
        XCTAssertThrowsError(try manager.importBasicModel(from: self.tempFile("hubert.pt", contents: Data(count: 8)), kind: .hubert)) { error in
            XCTAssertEqual(error as? ModelManagerError, .unsupportedFormat)
        }
        var limits = ModelManager.Limits()
        limits.maximumModelBytes = 16
        let smallManager = self.manager(limits: limits)
        XCTAssertThrowsError(try smallManager.importBasicModel(from: self.tempFile("big.onnx", contents: Data(count: 64)), kind: .hubert)) { error in
            XCTAssertEqual(error as? ModelManagerError, .tooLarge(limit: 16, actual: 64))
        }
        XCTAssertNil(smallManager.basicModelURL(for: .hubert))
    }

    func testImportMissingFileThrows() {
        let manager = self.manager()
        let missing = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("missing-\(UUID().uuidString).onnx")
        XCTAssertThrowsError(try manager.importBasicModel(from: missing, kind: .hubert)) { error in
            XCTAssertEqual(error as? ModelManagerError, .fileNotFound)
        }
    }

    func testDeleteBasicModel() throws {
        let manager = self.manager()
        _ = try manager.importBasicModel(from: self.tempFile("hubert.onnx", contents: Data(count: 8)), kind: .hubert)
        try manager.deleteBasicModel(kind: .hubert)
        XCTAssertNil(manager.basicModelURL(for: .hubert))
        // Deleting again is not an error.
        try manager.deleteBasicModel(kind: .hubert)
    }
}
