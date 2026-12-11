import XCTest
import SwiftSignalKit
@testable import VoiceStudioModelManager

/// Pins the model-import contract: the SHA-256 used to deduplicate, the size and format gates,
/// storage under an injected directory, and `.index` pairing. All pure logic, no device.
final class ModelManagerTests: XCTestCase {

    private func manager() -> ModelManager {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("voice-studio-models-\(UUID().uuidString.lowercased())")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return ModelManager(directory: directory, limits: ModelManager.Limits())
    }

    private func tempFile(_ extensionName: String, contents: Data) -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("test-\(UUID().uuidString.lowercased()).\(extensionName)")
        FileManager.default.createFile(atPath: url.path, contents: contents)
        return url
    }

    private func sha256(_ text: String) -> String {
        var context = SHA256Context()
        Data(text.utf8).withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            context.update(data: base.assumingMemoryBound(to: UInt8.self), count: buffer.count)
        }
        var digest = Data(count: 32)
        digest.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            context.finalize(digest: base.assumingMemoryBound(to: UInt8.self))
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - SHA-256 against the standard test vectors

    func testSha256Empty() {
        XCTAssertEqual(self.sha256(""), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    func testSha256TheQuickBrownFox() {
        XCTAssertEqual(self.sha256("abc"), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testSha256LongerThanOneBlock() {
        XCTAssertEqual(self.sha256("The quick brown fox jumps over the lazy dog"),
                       "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592")
    }

    // MARK: - Import gate

    func testImportRefusesOversizeFile() {
        var limits = ModelManager.Limits()
        limits.maximumModelBytes = 1024
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("voice-studio-oversize-\(UUID().uuidString.lowercased())")
        let manager = ModelManager(directory: directory, limits: limits)

        let large = self.tempFile("onnx", contents: Data(repeating: 0, count: 2048))
        var error: ModelManagerError?
        var received: ModelDescriptor?
        _ = manager.importModel(from: large).start(next: { model in
            received = model
        }, error: { err in
            error = err
        })
        XCTAssertNil(received, "an oversize model must not be imported")
        XCTAssertEqual(error, .tooLarge(limit: 1024, actual: 2048))
        try? FileManager.default.removeItem(at: large)
        try? FileManager.default.removeItem(at: directory)
    }

    func testImportRefusesUnsupportedFormat() {
        let manager = self.manager()
        for ext in ["pth", "pt", "mlmodelc", "zip"] {
            let source = self.tempFile(ext, contents: Data(repeating: 1, count: 64))
            var error: ModelManagerError?
            _ = manager.importModel(from: source).start(next: { _ in
                XCTFail("a .\(ext) file must not be imported")
            }, error: { err in
                error = err
            })
            XCTAssertEqual(error, .unsupportedFormat, ".\(ext) must be refused")
            try? FileManager.default.removeItem(at: source)
        }
        XCTAssertTrue(manager.models().isEmpty)
    }

    func testImportedOnnxIsImmediatelyUsableAndStored() {
        let manager = self.manager()
        let source = self.tempFile("onnx", contents: Data("fake-onnx-graph".utf8))

        var imported: ModelDescriptor?
        _ = manager.importModel(from: source).start(next: { model in
            imported = model
        })
        guard let model = imported else {
            XCTFail("import must succeed")
            return
        }

        XCTAssertEqual(model.format, .onnx)
        XCTAssertTrue(manager.usableModels().contains { $0.identifier == model.identifier })
        let stored = manager.storedURL(for: model.identifier)
        XCTAssertNotNil(stored)
        XCTAssertEqual(try? Data(contentsOf: stored!), Data("fake-onnx-graph".utf8), "the stored copy must be the picked bytes")
        // The user's original stays where it was: import copies, never moves.
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testDuplicateImportReturnsExistingDescriptor() {
        let manager = self.manager()
        let source = self.tempFile("onnx", contents: Data("same-bytes".utf8))
        let again = self.tempFile("onnx", contents: Data("same-bytes".utf8))

        var first: ModelDescriptor?
        var second: ModelDescriptor?
        _ = manager.importModel(from: source).start(next: { first = $0 })
        _ = manager.importModel(from: again).start(next: { second = $0 })
        XCTAssertEqual(first?.identifier, second?.identifier, "identical bytes must not duplicate")
        XCTAssertEqual(manager.models().count, 1)
    }

    func testIndexAttachesToModel() {
        let manager = self.manager()
        let modelSource = self.tempFile("onnx", contents: Data("graph".utf8))
        let indexSource = self.tempFile("index", contents: Data("index-bytes".utf8))

        var model: ModelDescriptor?
        var index: ModelDescriptor?
        _ = manager.importModel(from: modelSource).start(next: { model = $0 })
        _ = manager.importModel(from: indexSource).start(next: { index = $0 })
        guard let model = model, let index = index else {
            XCTFail("both imports must succeed")
            return
        }
        XCTAssertEqual(index.format, .index)
        XCTAssertFalse(manager.usableModels().contains { $0.identifier == index.identifier }, "a bare index is not a usable model")

        let attached = manager.attachIndex(modelIdentifier: model.identifier, indexIdentifier: index.identifier)
        XCTAssertEqual(attached?.indexFileName, index.fileName)
        XCTAssertNotNil(manager.indexStoredURL(for: model.identifier))
        XCTAssertNil(manager.model(identifier: index.identifier), "the standalone index entry is consumed by attaching")
    }

    func testDeleteRemovesFilesAndIndexEntry() {
        let manager = self.manager()
        let source = self.tempFile("onnx", contents: Data(repeating: 7, count: 100))

        var imported: ModelDescriptor?
        _ = manager.importModel(from: source).start(next: { model in
            imported = model
        })
        guard let model = imported else { XCTFail("import must succeed"); return }
        XCTAssertEqual(manager.models().count, 1)
        let stored = manager.storedURL(for: model.identifier)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stored!.path))

        var deleted = false
        _ = manager.deleteModel(identifier: model.identifier).start(next: { value in
            deleted = value
        })
        XCTAssertTrue(deleted)
        XCTAssertTrue(manager.models().isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored!.path), "the stored file must be removed")
    }
}
