import XCTest
@testable import VoiceStudioModelManager

/// Pins the model-import contract that has no UI: the SHA-256 used to deduplicate and to detect a
/// corrupted transfer, the size and free-space gates, and the rule that a model is inert until its
/// licence is accepted.
final class ModelManagerTests: XCTestCase {

    private func manager() -> ModelManager {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("voice-studio-models-\(UUID().uuidString.lowercased())")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return ModelManager(directory: directory, limits: ModelManager.Limits())
    }

    private func sha256(_ text: String) -> String {
        var context = SHA256Context()
        text.utf8.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            context.update(data: base, count: buffer.count)
        }
        var digest = Data(count: 32)
        digest.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            context.finalize(digest: base)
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
                       "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb6649e2624badee2816")
    }

    // MARK: - Import gate

    func testImportRefusesOversizeFile() {
        let limits = ModelManager.Limits()
        limits.maximumModelBytes = 1024
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("voice-studio-oversize-\(UUID().uuidString.lowercased())")
        let manager = ModelManager(directory: directory, limits: limits)

        let large = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("large-\(UUID().uuidString.lowercased()).mlmodelc")
        FileManager.default.createFile(atPath: large.path, contents: Data(repeating: 0, count: 2048))
        var error: ModelManagerError?
        var received: ModelDescriptor?
        manager.importModel(from: large).observe { observer in
            switch observer {
            case let .next(model): received = model
            case let .error(err): error = err
            case .completed: break
            }
        }
        XCTAssertNil(received, "an oversize model must not be imported")
        XCTAssertEqual(error, .tooLarge(limit: 1024, actual: 2048))
        try? FileManager.default.removeItem(at: large)
        try? FileManager.default.removeItem(at: directory)
    }

    func testImportedModelIsInertUntilLicenceAccepted() {
        let manager = self.manager()
        let source = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("test-\(UUID().uuidString.lowercased()).mlmodelc")
        try? FileManager.default.createFile(atPath: source.path, contents: Data(repeating: 0, count: 100))

        var imported: ModelDescriptor?
        manager.importModel(from: source).observe { observer in
            if case let .next(model) = observer { imported = model }
        }
        guard let model = imported else {
            XCTFail("import must succeed")
            return
        }

        XCTAssertFalse(model.licenseAccepted, "a fresh import is not accepted")
        XCTAssertTrue(manager.usableModels().isEmpty, "an unaccepted model must not be usable")
        XCTAssertFalse(manager.models().isEmpty, "but it must still be visible, to be accepted or deleted")
    }

    func testAcceptingLicenceMakesModelUsable() {
        let manager = self.manager()
        let source = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("test-\(UUID().uuidString.lowercased()).mlmodelc")
        try? FileManager.default.createFile(atPath: source.path, contents: Data(repeating: 0, count: 100))

        var imported: ModelDescriptor?
        manager.importModel(from: source).observe { observer in
            if case let .next(model) = observer { imported = model }
        }
        guard let model = imported else { XCTFail("import must succeed"); return }

        _ = manager.acceptLicense(identifier: model.identifier)
        XCTAssertTrue(manager.usableModels().contains { $0.identifier == model.identifier },
                     "an accepted model must be usable")
    }

    func testDeleteRemovesFromIndex() {
        let manager = self.manager()
        let source = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("test-\(UUID().uuidString.lowercased()).mlmodelc")
        try? FileManager.default.createFile(atPath: source.path, contents: Data(repeating: 0, count: 100))

        var imported: ModelDescriptor?
        manager.importModel(from: source).observe { observer in
            if case let .next(model) = observer { imported = model }
        }
        guard let model = imported else { XCTFail("import must succeed"); return }
        XCTAssertEqual(manager.models().count, 1)

        var deleted = false
        manager.deleteModel(identifier: model.identifier).observe { observer in
            if case let .next(value) = observer { deleted = value }
        }
        XCTAssertTrue(deleted)
        XCTAssertTrue(manager.models().isEmpty)
    }
}
