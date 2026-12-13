import Foundation
import SwiftSignalKit

public enum ModelManagerError: Error, Equatable {
    case fileNotFound
    case unsupportedFormat
    /// The file is larger than the configured limit.
    case tooLarge(limit: Int64, actual: Int64)
    case storageUnavailable
}

/// One imported model file: a voice-conversion `.onnx` graph, or a retrieval `.index` that
/// belongs to one. Pure metadata plus a file name inside the models directory — nothing is
/// loaded into memory by importing, and no session exists until processing asks for one.
public struct ModelDescriptor: Equatable {
    public enum Format: String, CaseIterable {
        case onnx = "onnx"
        case index = "index"
    }

    public let identifier: String
    public let displayName: String
    public let format: Format
    /// Stored file name inside the models directory (identifier + extension).
    public let fileName: String
    /// For an `.onnx` descriptor: stored file name of its paired `.index`, if one was attached.
    public var indexFileName: String?
    /// Size on disk in bytes, as imported.
    public let byteSize: Int64
    /// SHA-256 of the file as imported, so re-importing the same bytes recognises itself.
    public let checksum: String
    /// Free-text provenance recorded at import (the picker, a download URL, ...).
    public let source: String?
    public let importedAt: Date

    public init(identifier: String, displayName: String, format: Format, fileName: String, indexFileName: String? = nil, byteSize: Int64, checksum: String, source: String?, importedAt: Date) {
        self.identifier = identifier
        self.displayName = displayName
        self.format = format
        self.fileName = fileName
        self.indexFileName = indexFileName
        self.byteSize = byteSize
        self.checksum = checksum
        self.source = source
        self.importedAt = importedAt
    }
}

/// One shared basic model every character voice needs (HuBERT features today;
/// RMVPE pitch later). Stored once under its canonical file name, independent
/// of how many voice models exist.
public enum BasicModelKind: String, CaseIterable {
    case hubert

    public var fileName: String {
        return "\(self.rawValue).onnx"
    }

    public var displayName: String {
        switch self {
        case .hubert:
            return "HuBERT"
        }
    }
}

public struct BasicModelDescriptor: Equatable {
    public let kind: BasicModelKind
    public let fileName: String
    public let byteSize: Int64
    public let importedAt: Date

    public init(kind: BasicModelKind, fileName: String, byteSize: Int64, importedAt: Date) {
        self.kind = kind
        self.fileName = fileName
        self.byteSize = byteSize
        self.importedAt = importedAt
    }
}

/// Imports, stores, and deletes ONNX voice models.
///
/// The constraints this type exists to enforce:
///
/// * **Files, not code.** A model is data handed to ONNX Runtime at processing time; importing
///   copies bytes and records metadata, nothing executes.
/// * **Nothing leaves the device.** Importing is a local copy from the Files app; there is no
///   download path in this module at all.
/// * **Application Support only.** Models are user data, so they live where the system does not
///   purge them — never in Caches, never behind an entitlement.
public final class ModelManager: @unchecked Sendable {
    public struct Limits {
        /// Largest file accepted, in bytes. A converted RVC graph is tens of megabytes; 512 MB
        /// is generous headroom that still refuses accidents before copying.
        public var maximumModelBytes: Int64 = 512 * 1024 * 1024
        /// Fraction of free space that must remain after import.
        public var minimumFreeSpaceFraction: Double = 0.15

        public init() {}
    }

    private let queue = DispatchQueue(label: "VoiceStudio.ModelManager")
    private let fileManager = FileManager.default
    public let limits: Limits

    private let modelsDirectory: URL
    private let indexURL: URL
    private var index: [String: ModelDescriptor] = [:]

    public init(directory: URL? = nil, limits: Limits = Limits()) {
        self.limits = limits
        let base = directory ?? Self.defaultModelsDirectory()
        self.modelsDirectory = base
        self.indexURL = base.appendingPathComponent("index.json")
        self.loadIndex()
    }

    public static func defaultModelsDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return support.appendingPathComponent("voice-studio/models", isDirectory: true)
    }

    // MARK: - Index persistence

    private func loadIndex() {
        guard let data = try? Data(contentsOf: self.indexURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
            self.index = [:]
            return
        }
        var result: [String: ModelDescriptor] = [:]
        for (key, value) in object {
            guard let descriptor = Self.descriptor(from: value) else { continue }
            result[key] = descriptor
        }
        self.index = result
    }

    private func saveIndex() {
        var object: [String: [String: Any]] = [:]
        for (key, value) in self.index {
            object[key] = Self.json(from: value)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted]) else { return }
        try? self.fileManager.createDirectory(at: self.modelsDirectory, withIntermediateDirectories: true)
        try? data.write(to: self.indexURL, options: .atomic)
    }

    private static func json(from descriptor: ModelDescriptor) -> [String: Any] {
        return [
            "identifier": descriptor.identifier,
            "displayName": descriptor.displayName,
            "format": descriptor.format.rawValue,
            "fileName": descriptor.fileName,
            "indexFileName": descriptor.indexFileName ?? "",
            "byteSize": descriptor.byteSize,
            "checksum": descriptor.checksum,
            "source": descriptor.source ?? "",
            "importedAt": descriptor.importedAt.timeIntervalSince1970,
        ]
    }

    private static func descriptor(from json: [String: Any]) -> ModelDescriptor? {
        guard let identifier = json["identifier"] as? String,
              let displayName = json["displayName"] as? String,
              let formatRaw = json["format"] as? String,
              let format = ModelDescriptor.Format(rawValue: formatRaw),
              let fileName = json["fileName"] as? String,
              let byteSize = json["byteSize"] as? Int64,
              let checksum = json["checksum"] as? String else {
            return nil
        }
        let indexFileName = (json["indexFileName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let source = (json["source"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let importedAt = (json["importedAt"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
        return ModelDescriptor(
            identifier: identifier,
            displayName: displayName,
            format: format,
            fileName: fileName,
            indexFileName: indexFileName,
            byteSize: byteSize,
            checksum: checksum,
            source: source,
            importedAt: importedAt
        )
    }

    // MARK: - Queries

    public func models() -> [ModelDescriptor] {
        return self.queue.sync {
            return self.index.values.sorted { $0.importedAt > $1.importedAt }
        }
    }

    public func model(identifier: String) -> ModelDescriptor? {
        return self.queue.sync { self.index[identifier] }
    }

    /// Models a profile can select: imported `.onnx` graphs. An `.index` on its own is not a
    /// model anyone can pick; it only matters attached to one.
    public func usableModels() -> [ModelDescriptor] {
        return self.models().filter { $0.format == .onnx }
    }

    public func modelsDirectoryPath() -> String {
        return self.modelsDirectory.path
    }

    /// URL of the stored file for a descriptor, or nil if it is not stored there.
    public func storedURL(for identifier: String) -> URL? {
        guard let descriptor = self.model(identifier: identifier) else { return nil }
        return self.modelsDirectory.appendingPathComponent(descriptor.fileName)
    }

    /// URL of the `.index` paired with a model, if one is attached and present.
    public func indexStoredURL(for identifier: String) -> URL? {
        guard let descriptor = self.model(identifier: identifier), let fileName = descriptor.indexFileName else { return nil }
        let url = self.modelsDirectory.appendingPathComponent(fileName)
        return self.fileManager.fileExists(atPath: url.path) ? url : nil
    }

    public func totalBytes() -> Int64 {
        return self.queue.sync { self.index.values.reduce(0) { $0 + $1.byteSize } }
    }

    // MARK: - Import

    /// Import one model file the user picked.
    ///
    /// The source is copied, never moved: the user's file stays where they put it, and Voice
    /// Studio works from its own copy so a later deletion in Files cannot corrupt an active
    /// model. Importing the same bytes again returns the existing descriptor.
    public func importModel(from sourceURL: URL, displayName: String? = nil, source: String? = nil) -> Signal<ModelDescriptor, ModelManagerError> {
        return Signal { [weak self] observer in
            guard let self = self else {
                observer.putError(.fileNotFound)
                observer.putCompletion()
                return EmptyDisposable
            }

            let fileManager = self.fileManager
            guard fileManager.fileExists(atPath: sourceURL.path) else {
                observer.putError(.fileNotFound)
                observer.putCompletion()
                return EmptyDisposable
            }

            guard let attributes = try? fileManager.attributesOfItem(atPath: sourceURL.path),
                  let fileSize = attributes[.size] as? Int64 else {
                observer.putError(.fileNotFound)
                observer.putCompletion()
                return EmptyDisposable
            }

            guard fileSize <= self.limits.maximumModelBytes else {
                observer.putError(.tooLarge(limit: self.limits.maximumModelBytes, actual: fileSize))
                observer.putCompletion()
                return EmptyDisposable
            }

            guard self.hasRoom(for: fileSize) else {
                observer.putError(.storageUnavailable)
                observer.putCompletion()
                return EmptyDisposable
            }

            guard let format = Self.format(of: sourceURL) else {
                observer.putError(.unsupportedFormat)
                observer.putCompletion()
                return EmptyDisposable
            }

            let checksum: String
            do {
                checksum = try self.sha256(of: sourceURL)
            } catch {
                observer.putError(.fileNotFound)
                observer.putCompletion()
                return EmptyDisposable
            }

            // Same bytes already imported: return the existing entry rather than duplicating it.
            if let existing = self.queue.sync(execute: { self.index.values.first(where: { $0.checksum == checksum && $0.format == format }) }) {
                observer.putNext(existing)
                observer.putCompletion()
                return EmptyDisposable
            }

            let identifier = UUID().uuidString.lowercased()
            let fileName = "\(identifier).\(format.rawValue)"
            let destination = self.modelsDirectory.appendingPathComponent(fileName)

            do {
                try fileManager.createDirectory(at: self.modelsDirectory, withIntermediateDirectories: true)
                try fileManager.copyItem(at: sourceURL, to: destination)
            } catch {
                observer.putError(.storageUnavailable)
                observer.putCompletion()
                return EmptyDisposable
            }

            let descriptor = ModelDescriptor(
                identifier: identifier,
                displayName: displayName ?? sourceURL.deletingPathExtension().lastPathComponent,
                format: format,
                fileName: fileName,
                byteSize: fileSize,
                checksum: checksum,
                source: source,
                importedAt: Date()
            )

            self.queue.sync {
                self.index[identifier] = descriptor
                self.saveIndex()
            }

            observer.putNext(descriptor)
            observer.putCompletion()
            return EmptyDisposable
        }
    }

    /// Attach an imported `.index` descriptor to a model: the index file stays in place, the
    /// standalone index entry goes away, and the model now references it. Returns the updated
    /// model descriptor, or nil if either side is missing or of the wrong kind.
    @discardableResult
    public func attachIndex(modelIdentifier: String, indexIdentifier: String) -> ModelDescriptor? {
        return self.queue.sync {
            guard var model = self.index[modelIdentifier], model.format == .onnx,
                  let indexDescriptor = self.index[indexIdentifier], indexDescriptor.format == .index else {
                return nil
            }
            model.indexFileName = indexDescriptor.fileName
            self.index[modelIdentifier] = model
            self.index.removeValue(forKey: indexIdentifier)
            self.saveIndex()
            return model
        }
    }

    // MARK: - Deletion

    public func deleteModel(identifier: String) -> Signal<Bool, ModelManagerError> {
        return Signal { [weak self] observer in
            guard let self = self else {
                observer.putError(.fileNotFound)
                observer.putCompletion()
                return EmptyDisposable
            }

            var removedFiles: [String] = []
            self.queue.sync {
                if let descriptor = self.index[identifier] {
                    removedFiles.append(descriptor.fileName)
                    if let indexFileName = descriptor.indexFileName {
                        removedFiles.append(indexFileName)
                    }
                }
                // Deleting an `.index` that a model references un-pairs it instead of leaving a
                // dangling reference behind.
                for (modelId, descriptor) in self.index where descriptor.indexFileName != nil {
                    if let deleted = self.index[identifier], descriptor.indexFileName == deleted.fileName {
                        var updated = descriptor
                        updated.indexFileName = nil
                        self.index[modelId] = updated
                    }
                }
                self.index.removeValue(forKey: identifier)
                self.saveIndex()
            }
            for fileName in removedFiles {
                try? self.fileManager.removeItem(at: self.modelsDirectory.appendingPathComponent(fileName))
            }

            observer.putNext(true)
            observer.putCompletion()
            return EmptyDisposable
        }
    }

    /// Remove everything: model files, paired indexes, and the index.
    public func deleteAll() {
        let fileNames = self.queue.sync { return [String](self.index.values.map { $0.fileName } + self.index.values.compactMap { $0.indexFileName }) }
        for fileName in fileNames {
            try? self.fileManager.removeItem(at: self.modelsDirectory.appendingPathComponent(fileName))
        }
        self.queue.sync {
            self.index.removeAll()
            self.saveIndex()
        }
    }

    // MARK: - Basic models

    private var basicModelsDirectory: URL {
        return self.modelsDirectory.appendingPathComponent("basic-models", isDirectory: true)
    }

    public func basicModelURL(for kind: BasicModelKind) -> URL? {
        return self.queue.sync {
            let url = self.basicModelsDirectory.appendingPathComponent(kind.fileName)
            return self.fileManager.fileExists(atPath: url.path) ? url : nil
        }
    }

    public func basicModelDescriptor(for kind: BasicModelKind) -> BasicModelDescriptor? {
        return self.queue.sync {
            let url = self.basicModelsDirectory.appendingPathComponent(kind.fileName)
            guard let attributes = try? self.fileManager.attributesOfItem(atPath: url.path),
                  let size = attributes[.size] as? Int64 else {
                return nil
            }
            let modified = (attributes[.modificationDate] as? Date) ?? Date()
            return BasicModelDescriptor(kind: kind, fileName: kind.fileName, byteSize: size, importedAt: modified)
        }
    }

    /// Copy a basic model into the store under its canonical name, replacing
    /// any previous copy. Synchronous file work: call from a background queue.
    public func importBasicModel(from sourceURL: URL, kind: BasicModelKind) throws -> BasicModelDescriptor {
        guard sourceURL.pathExtension.lowercased() == "onnx" else {
            throw ModelManagerError.unsupportedFormat
        }
        guard self.fileManager.fileExists(atPath: sourceURL.path) else {
            throw ModelManagerError.fileNotFound
        }
        let size = ((try? self.fileManager.attributesOfItem(atPath: sourceURL.path)[.size] as? Int64) ?? 0)
        guard size <= self.limits.maximumModelBytes else {
            throw ModelManagerError.tooLarge(limit: self.limits.maximumModelBytes, actual: size)
        }
        guard self.hasRoom(for: size) else {
            throw ModelManagerError.storageUnavailable
        }
        return try self.queue.sync {
            try self.fileManager.createDirectory(at: self.basicModelsDirectory, withIntermediateDirectories: true)
            let destination = self.basicModelsDirectory.appendingPathComponent(kind.fileName)
            if self.fileManager.fileExists(atPath: destination.path) {
                try self.fileManager.removeItem(at: destination)
            }
            try self.fileManager.copyItem(at: sourceURL, to: destination)
            return BasicModelDescriptor(kind: kind, fileName: kind.fileName, byteSize: size, importedAt: Date())
        }
    }

    public func deleteBasicModel(kind: BasicModelKind) throws {
        try self.queue.sync {
            let url = self.basicModelsDirectory.appendingPathComponent(kind.fileName)
            if self.fileManager.fileExists(atPath: url.path) {
                try self.fileManager.removeItem(at: url)
            }
        }
    }

    // MARK: - Validation

    /// Whether importing `bytes` would leave the device with enough free space.
    func hasRoom(for bytes: Int64) -> Bool {
        guard let attributes = try? self.fileManager.attributesOfFileSystem(forPath: self.modelsDirectory.path) else {
            // No attribute read: do not refuse on the basis of a guess.
            return true
        }
        guard let free = attributes[.systemFreeSize] as? Int64 else { return true }
        let required = bytes + Int64(Double(bytes) * self.limits.minimumFreeSpaceFraction)
        return free > required
    }

    static func format(of url: URL) -> ModelDescriptor.Format? {
        switch url.pathExtension.lowercased() {
        case "onnx": return .onnx
        case "index": return .index
        default: return nil
        }
    }

    private func sha256(of url: URL) throws -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw ModelManagerError.fileNotFound
        }
        defer {
            try? handle.close()
        }

        var context = SHA256Context()
        while true {
            let chunk = (try? handle.read(upToCount: 1024 * 1024)) ?? Data()
            if chunk.isEmpty { break }
            chunk.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                context.update(data: base.assumingMemoryBound(to: UInt8.self), count: buffer.count)
            }
        }
        var digest = Data(count: 32)
        digest.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            context.finalize(digest: base.assumingMemoryBound(to: UInt8.self))
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// Minimal SHA-256, so the manager does not need a dependency on a crypto module just to compare
/// bytes. Verified against the standard test vectors in `ModelManagerTests`.
struct SHA256Context {
    private var state: [UInt32] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ]
    private var buffer = [UInt8]()
    private var totalLength: UInt64 = 0

    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    mutating func update(data: UnsafePointer<UInt8>, count: Int) {
        self.totalLength += UInt64(count)
        self.buffer.append(contentsOf: UnsafeBufferPointer(start: data, count: count))
        while self.buffer.count >= 64 {
            let block = Array(self.buffer.prefix(64))
            self.buffer.removeFirst(64)
            self.process(block: block)
        }
    }

    mutating func finalize(digest: UnsafeMutablePointer<UInt8>) {
        let bitLength = self.totalLength * 8
        self.buffer.append(0x80)
        while self.buffer.count % 64 != 56 {
            self.buffer.append(0)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            self.buffer.append(UInt8((bitLength >> UInt64(shift)) & 0xff))
        }
        while self.buffer.count >= 64 {
            let block = Array(self.buffer.prefix(64))
            self.buffer.removeFirst(64)
            self.process(block: block)
        }
        for i in 0 ..< 8 {
            digest[i * 4 + 0] = UInt8((self.state[i] >> 24) & 0xff)
            digest[i * 4 + 1] = UInt8((self.state[i] >> 16) & 0xff)
            digest[i * 4 + 2] = UInt8((self.state[i] >> 8) & 0xff)
            digest[i * 4 + 3] = UInt8(self.state[i] & 0xff)
        }
    }

    private mutating func process(block: [UInt8]) {
        var w = [UInt32](repeating: 0, count: 64)
        for i in 0 ..< 16 {
            w[i] = (UInt32(block[i * 4]) << 24) | (UInt32(block[i * 4 + 1]) << 16) | (UInt32(block[i * 4 + 2]) << 8) | UInt32(block[i * 4 + 3])
        }
        for i in 16 ..< 64 {
            let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
        }

        var a = self.state[0], b = self.state[1], c = self.state[2], d = self.state[3]
        var e = self.state[4], f = self.state[5], g = self.state[6], h = self.state[7]

        for i in 0 ..< 64 {
            let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
            let ch = (e & f) ^ (~e & g)
            let temp1 = h &+ s1 &+ ch &+ Self.k[i] &+ w[i]
            let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
            let maj = (a & b) ^ (a & c) ^ (b & c)
            let temp2 = s0 &+ maj

            h = g; g = f; f = e
            e = d &+ temp1
            d = c; c = b; b = a
            a = temp1 &+ temp2
        }

        self.state[0] &+= a
        self.state[1] &+= b
        self.state[2] &+= c
        self.state[3] &+= d
        self.state[4] &+= e
        self.state[5] &+= f
        self.state[6] &+= g
        self.state[7] &+= h
    }

    private func rotr(_ value: UInt32, _ amount: UInt32) -> UInt32 {
        return (value >> amount) | (value << (32 - amount))
    }
}
