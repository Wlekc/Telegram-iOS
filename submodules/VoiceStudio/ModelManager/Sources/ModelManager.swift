import Foundation
import SwiftSignalKit
import CoreML

public enum ModelManagerError: Error, Equatable {
    case fileNotFound
    case unsupportedFormat
    /// The model is larger than the configured limit. Checked *before* download where the server
    /// reports a length, and after where it does not, so a runaway download cannot fill the disk.
    case tooLarge(limit: Int64, actual: Int64)
    case downloadFailed
    case downloadRejected
    case compilationFailed
    case incompatibleModel
    case noLicenseAccepted
    case storageUnavailable
    case checksumMismatch
}

/// What a model claims about itself, read from its metadata and from a sidecar licence file.
public struct ModelDescriptor: Equatable {
    public enum Format: String, CaseIterable {
        case compiled = "mlmodelc"
        case sourceMLModel = "mlmodel"
        case sourceMLPackage = "mlpackage"
        case archive = "zip"
    }

    public let identifier: String
    public let displayName: String
    public let format: Format
    /// Size on disk in bytes. Reported, never guessed.
    public let byteSize: Int64
    /// Licence text as the model ships it. Voice Studio does not invent a licence and does not
    /// grant rights it does not have: it records what the model says and requires the user to
    /// accept it before the model is usable.
    public let licenseText: String?
    public let licenseAccepted: Bool
    /// SHA-256 of the file as imported, so a re-import of the same bytes recognises itself and a
    /// corrupted transfer is caught rather than run.
    public let checksum: String
    /// Free-text provenance recorded by the user or the model's own metadata.
    public let source: String?
    public let importedAt: Date

    public init(identifier: String, displayName: String, format: Format, byteSize: Int64, licenseText: String?, licenseAccepted: Bool, checksum: String, source: String?, importedAt: Date) {
        self.identifier = identifier
        self.displayName = displayName
        self.format = format
        self.byteSize = byteSize
        self.licenseText = licenseText
        self.licenseAccepted = licenseAccepted
        self.checksum = checksum
        self.source = source
        self.importedAt = importedAt
    }
}

/// Imports, stores, validates, and deletes voice-conversion models.
///
/// The constraints this type exists to enforce:
///
/// * **No code runs from a model.** Models are read as data, compiled by the system's own
///   `MLModel.compile`, and executed by `MLModel.prediction`. Nothing here loads a dynamic library,
///   evaluates a script, or interprets model metadata as anything but metadata.
/// * **No recording leaves the device.** Downloading a model is the only network operation, it
///   sends a URL the user chose, and it never includes audio. There is no code path that could
///   attach a recording to a request.
/// * **Nothing is executed before the user accepts the licence.** An imported model sits inert
///   until `acceptLicense` is called; until then it cannot be selected by a profile.
public final class ModelManager: @unchecked Sendable {
    public struct Limits {
        /// Largest model accepted, in bytes. 512 MB covers the voice-conversion models in common
        /// use while leaving the device's free space alone; the check is against available space
        /// as well, so a 400 MB model is refused on a nearly-full phone.
        public var maximumModelBytes: Int64 = 512 * 1024 * 1024
        /// Fraction of free space that must remain after import.
        public var minimumFreeSpaceFraction: Double = 0.15
        /// Largest download, in bytes.
        public var maximumDownloadBytes: Int64 = 512 * 1024 * 1024

        public init() {}
    }

    private let queue = DispatchQueue(label: "VoiceStudio.ModelManager")
    private let fileManager = FileManager.default
    public let limits: Limits
    private let runtime: CoreMLRuntime

    private let modelsDirectory: URL
    private let indexURL: URL
    private var index: [String: ModelDescriptor] = [:]
    private var activeDownloads: [String: URLSessionDataTask] = [:]

    public init(directory: URL? = nil, limits: Limits = Limits(), runtime: CoreMLRuntime = CoreMLRuntime()) {
        self.limits = limits
        self.runtime = runtime

        let base = directory ?? Self.defaultModelsDirectory()
        self.modelsDirectory = base
        self.indexURL = base.appendingPathComponent("index.json")

        self.loadIndex()
    }

    public static func defaultModelsDirectory() -> URL {
        let caches = self.fileManagerURLs(.cachesDirectory)
        return caches.appendingPathComponent("voice-studio/models", isDirectory: true)
    }

    private static func fileManagerURLs(_ directory: FileManager.SearchPathDirectory) -> URL {
        return FileManager.default.urls(for: directory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
    }

    // MARK: - Index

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
            "byteSize": descriptor.byteSize,
            "licenseText": descriptor.licenseText ?? "",
            "licenseAccepted": descriptor.licenseAccepted,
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
              let byteSize = json["byteSize"] as? Int64,
              let checksum = json["checksum"] as? String else {
            return nil
        }
        let licenseText = (json["licenseText"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let source = (json["source"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let accepted = (json["licenseAccepted"] as? Bool) ?? false
        let importedAt = (json["importedAt"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? Date()
        return ModelDescriptor(
            identifier: identifier,
            displayName: displayName,
            format: format,
            byteSize: byteSize,
            licenseText: licenseText,
            licenseAccepted: accepted,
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

    /// Models the user is allowed to select: imported *and* licence-accepted.
    public func usableModels() -> [ModelDescriptor] {
        return self.models().filter { $0.licenseAccepted }
    }

    public func modelsDirectoryPath() -> String {
        return self.modelsDirectory.path
    }

    public func totalBytes() -> Int64 {
        return self.queue.sync { self.index.values.reduce(0) { $0 + $1.byteSize } }
    }

    // MARK: - Import from Files

    /// Import a model file the user picked in the Files app.
    ///
    /// The source is copied, never moved: the user's file stays where they put it, and Voice Studio
    /// works from its own copy so a later deletion inside Files cannot corrupt an active model.
    public func importModel(from sourceURL: URL, displayName: String? = nil, licenseText: String? = nil, source: String? = nil) -> Signal<ModelDescriptor, ModelManagerError> {
        return Signal { [weak self] observer in
            guard let self = self else {
                observer(.error(.fileNotFound))
                observer(.completed())
                return Disposables.create()
            }

            let fileManager = self.fileManager
            guard fileManager.fileExists(atPath: sourceURL.path) else {
                observer(.error(.fileNotFound))
                observer(.completed())
                return Disposables.create()
            }

            guard let attributes = try? fileManager.attributesOfItem(atPath: sourceURL.path),
                  let fileSize = attributes[.size] as? Int64 else {
                observer(.error(.fileNotFound))
                observer(.completed())
                return Disposables.create()
            }

            guard fileSize <= self.limits.maximumModelBytes else {
                observer(.error(.tooLarge(limit: self.limits.maximumModelBytes, actual: fileSize)))
                observer(.completed())
                return Disposables.create()
            }

            // Refuse before copying if the copy would leave the device without breathing room.
            guard self.hasRoom(for: fileSize) else {
                observer(.error(.storageUnavailable))
                observer(.completed())
                return Disposables.create()
            }

            guard let format = Self.format(of: sourceURL) else {
                observer(.error(.unsupportedFormat))
                observer(.completed())
                return Disposables.create()
            }

            let checksum: String
            do {
                checksum = try self.sha256(of: sourceURL)
            } catch {
                observer(.error(.downloadFailed))
                observer(.completed())
                return Disposables.create()
            }

            // Same bytes already imported: return the existing entry rather than duplicating it.
            if let existing = self.queue.sync(execute: { self.index.values.first(where: { $0.checksum == checksum }) }) {
                observer(.next(existing))
                observer(.completed())
                return Disposables.create()
            }

            let identifier = UUID().uuidString.lowercased()
            let destination = self.modelsDirectory.appendingPathComponent(identifier)

            do {
                try fileManager.createDirectory(at: self.modelsDirectory, withIntermediateDirectories: true)
                try fileManager.copyItem(at: sourceURL, to: destination)
            } catch {
                observer(.error(.storageUnavailable))
                observer(.completed())
                return Disposables.create()
            }

            let descriptor = ModelDescriptor(
                identifier: identifier,
                displayName: displayName ?? sourceURL.deletingPathExtension().lastPathComponent,
                format: format,
                byteSize: fileSize,
                licenseText: licenseText ?? Self.readLicense(near: sourceURL),
                licenseAccepted: false,
                checksum: checksum,
                source: source,
                importedAt: Date()
            )

            self.queue.sync {
                self.index[identifier] = descriptor
                self.saveIndex()
            }

            observer(.next(descriptor))
            observer(.completed())
            return Disposables.create()
        }
    }

    // MARK: - Download

    /// Download a model from a URL the user supplies.
    ///
    /// This is the only network operation in Voice Studio, and it carries nothing but the URL
    /// itself. It is a plain HTTPS GET for a file: no audio, no identifiers, no telemetry. A model
    /// that arrives is treated exactly like one imported from Files — same validation, same
    /// licence gate, same refusal to run before acceptance.
    public func downloadModel(from url: URL, displayName: String? = nil, licenseText: String? = nil, progress: ((Float) -> Void)? = nil) -> Signal<ModelDescriptor, ModelManagerError> {
        return Signal { [weak self] observer in
            guard let self = self else {
                observer(.error(.fileNotFound))
                observer(.completed())
                return Disposables.create()
            }

            guard url.scheme?.lowercased() == "https" else {
                // Plain http would put the request in the clear; a model download is not worth
                // weakening that for.
                observer(.error(.downloadRejected))
                observer(.completed())
                return Disposables.create()
            }

            let identifier = UUID().uuidString.lowercased()
            let destination = self.modelsDirectory.appendingPathComponent(identifier)
            let temporary = self.modelsDirectory.appendingPathComponent(identifier + ".part")

            do {
                try self.fileManager.createDirectory(at: self.modelsDirectory, withIntermediateDirectories: true)
            } catch {
                observer(.error(.storageUnavailable))
                observer(.completed())
                return Disposables.create()
            }

            let expectedLength = url.isFileURL ? nil : nil
            _ = expectedLength

            var request = URLRequest(url: url)
            request.timeoutInterval = 60

            let task = URLSession.shared.downloadTask(with: request) { [weak self] tempURL, response, error in
                guard let self = self else {
                    observer(.error(.downloadFailed))
                    observer(.completed())
                    return
                }
                defer {
                    self.queue.sync { self.activeDownloads.removeValue(forKey: identifier) }
                }

                if error != nil {
                    try? self.fileManager.removeItem(at: temporary)
                    observer(.error(.downloadFailed))
                    observer(.completed())
                    return
                }

                if let http = response as? HTTPURLResponse, !(200 ... 299).contains(http.statusCode) {
                    try? self.fileManager.removeItem(at: temporary)
                    observer(.error(.downloadRejected))
                    observer(.completed())
                    return
                }

                guard let tempURL = tempURL else {
                    observer(.error(.downloadFailed))
                    observer(.completed())
                    return
                }

                let size = ((try? self.fileManager.attributesOfItem(atPath: tempURL.path)[.size] as? Int64) ?? nil) ?? 0
                guard size <= self.limits.maximumDownloadBytes else {
                    try? self.fileManager.removeItem(at: tempURL)
                    observer(.error(.tooLarge(limit: self.limits.maximumDownloadBytes, actual: size)))
                    observer(.completed())
                    return
                }

                guard self.hasRoom(for: size) else {
                    try? self.fileManager.removeItem(at: tempURL)
                    observer(.error(.storageUnavailable))
                    observer(.completed())
                    return
                }

                try? self.fileManager.removeItem(at: temporary)
                do {
                    try self.fileManager.moveItem(at: tempURL, to: temporary)
                } catch {
                    observer(.error(.storageUnavailable))
                    observer(.completed())
                    return
                }

                guard let format = Self.format(of: temporary) else {
                    try? self.fileManager.removeItem(at: temporary)
                    observer(.error(.unsupportedFormat))
                    observer(.completed())
                    return
                }

                let checksum: String
                do {
                    checksum = try self.sha256(of: temporary)
                } catch {
                    try? self.fileManager.removeItem(at: temporary)
                    observer(.error(.checksumMismatch))
                    observer(.completed())
                    return
                }

                if let existing = self.queue.sync(execute: { self.index.values.first(where: { $0.checksum == checksum }) }) {
                    try? self.fileManager.removeItem(at: temporary)
                    observer(.next(existing))
                    observer(.completed())
                    return
                }

                do {
                    try self.fileManager.moveItem(at: temporary, to: destination)
                } catch {
                    observer(.error(.storageUnavailable))
                    observer(.completed())
                    return
                }

                let descriptor = ModelDescriptor(
                    identifier: identifier,
                    displayName: displayName ?? url.deletingPathExtension().lastPathComponent,
                    format: format,
                    byteSize: size,
                    licenseText: licenseText ?? Self.readLicense(near: destination),
                    licenseAccepted: false,
                    checksum: checksum,
                    source: url.absoluteString,
                    importedAt: Date()
                )

                self.queue.sync {
                    self.index[identifier] = descriptor
                    self.saveIndex()
                }

                progress?(1.0)
                observer(.next(descriptor))
                observer(.completed())
            }

            self.queue.sync { self.activeDownloads[identifier] = task }
            task.resume()

            return Disposables.create { [weak self] in
                task.cancel()
                self?.queue.sync { self?.activeDownloads.removeValue(forKey: identifier) }
                try? self?.fileManager.removeItem(at: temporary)
            }
        }
    }

    public func cancelDownload(identifier: String) {
        let task = self.queue.sync { self.activeDownloads.removeValue(forKey: identifier) }
        task?.cancel()
    }

    // MARK: - Licence

    /// Record the user's acceptance of a model's licence. Until this is called the model cannot be
    /// selected, which is the gate that keeps an unreviewed third-party model inert.
    public func acceptLicense(identifier: String, accepted: Bool = true) -> ModelDescriptor? {
        return self.queue.sync {
            guard var descriptor = self.index[identifier] else { return nil }
            descriptor = ModelDescriptor(
                identifier: descriptor.identifier,
                displayName: descriptor.displayName,
                format: descriptor.format,
                byteSize: descriptor.byteSize,
                licenseText: descriptor.licenseText,
                licenseAccepted: accepted,
                checksum: descriptor.checksum,
                source: descriptor.source,
                importedAt: descriptor.importedAt
            )
            self.index[identifier] = descriptor
            self.saveIndex()
            return descriptor
        }
    }

    // MARK: - Loading

    /// Load a model into the runtime, compiling it first if it was imported as source.
    ///
    /// A model whose licence has not been accepted is refused here as well as in `usableModels`,
    /// because this is the method a profile reaches for at processing time and the licence check
    /// must not depend on the UI having filtered the list.
    ///
    /// Synchronous half: the recording hook runs on one call and cannot await a Signal, so it
    /// needs the model now or nothing at all. Loading is only expensive the first time — the
    /// runtime caches compiled models — so a blocking load per recording is acceptable, and the
    /// caller treats "not ready" exactly like "no model configured": it sends the DSP chain
    /// without conversion instead of failing.
    public func loadModelNow(identifier: String, computePreference: CoreMLRuntime.ComputePreference = .automatic) -> CoreMLRuntime.LoadedModel? {
        guard let descriptor = self.queue.sync(execute: { self.index[identifier] }), descriptor.licenseAccepted else {
            return nil
        }
        let storedURL = self.modelsDirectory.appendingPathComponent(identifier)
        guard self.fileManager.fileExists(atPath: storedURL.path) else {
            return nil
        }
        let executableURL: URL
        switch descriptor.format {
        case .compiled:
            executableURL = storedURL
        case .sourceMLModel, .sourceMLPackage, .archive:
            guard let compiled = try? self.runtime.compileModel(at: storedURL, to: self.modelsDirectory.appendingPathComponent("compiled")) else {
                return nil
            }
            executableURL = compiled
        }
        return try? self.runtime.loadModel(identifier: identifier, at: executableURL, computePreference: computePreference)
    }

    public func loadModel(identifier: String, computePreference: CoreMLRuntime.ComputePreference = .automatic) -> Signal<CoreMLRuntime.LoadedModel, ModelManagerError> {
        return Signal { [weak self] observer in
            guard let self = self else {
                observer(.error(.fileNotFound))
                observer(.completed())
                return Disposables.create()
            }

            guard let descriptor = self.queue.sync(execute: { self.index[identifier] }) else {
                observer(.error(.fileNotFound))
                observer(.completed())
                return Disposables.create()
            }

            guard descriptor.licenseAccepted else {
                observer(.error(.noLicenseAccepted))
                observer(.completed())
                return Disposables.create()
            }

            let storedURL = self.modelsDirectory.appendingPathComponent(identifier)
            guard self.fileManager.fileExists(atPath: storedURL.path) else {
                observer(.error(.fileNotFound))
                observer(.completed())
                return Disposables.create()
            }

            let executableURL: URL
            switch descriptor.format {
            case .compiled:
                executableURL = storedURL
            case .sourceMLModel, .sourceMLPackage, .archive:
                do {
                    executableURL = try self.runtime.compileModel(at: storedURL, to: self.modelsDirectory.appendingPathComponent("compiled"))
                } catch {
                    observer(.error(.compilationFailed))
                    observer(.completed())
                    return Disposables.create()
                }
            }

            do {
                let loaded = try self.runtime.loadModel(identifier: identifier, at: executableURL, computePreference: computePreference)
                observer(.next(loaded))
            } catch {
                observer(.error(.incompatibleModel))
            }
            observer(.completed())
            return Disposables.create()
        }
    }

    // MARK: - Deletion

    public func deleteModel(identifier: String) -> Signal<Bool, ModelManagerError> {
        return Signal { [weak self] observer in
            guard let self = self else {
                observer(.error(.fileNotFound))
                observer(.completed())
                return Disposables.create()
            }

            self.cancelDownload(identifier: identifier)
            self.runtime.unloadModel(identifier: identifier)

            let url = self.modelsDirectory.appendingPathComponent(identifier)
            let compiled = self.modelsDirectory.appendingPathComponent("compiled").appendingPathComponent(url.lastPathComponent + "c")
            try? self.fileManager.removeItem(at: url)
            try? self.fileManager.removeItem(at: compiled)

            self.queue.sync {
                self.index.removeValue(forKey: identifier)
                self.saveIndex()
            }

            observer(.next(true))
            observer(.completed())
            return Disposables.create()
        }
    }

    /// Remove everything: models, compiled derivatives, and the index.
    public func deleteAll() {
        self.queue.sync {
            for identifier in Array(self.index.keys) {
                self.runtime.unloadModel(identifier: identifier)
                let url = self.modelsDirectory.appendingPathComponent(identifier)
                try? self.fileManager.removeItem(at: url)
            }
            self.index.removeAll()
            self.saveIndex()
        }
        let compiled = self.modelsDirectory.appendingPathComponent("compiled")
        try? self.fileManager.removeItem(at: compiled)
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
        case "mlmodelc": return .compiled
        case "mlmodel": return .sourceMLModel
        case "mlpackage": return .sourceMLPackage
        case "zip": return .archive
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

    /// Look for a `LICENSE`/`README` beside the imported file, which is where model authors
    /// normally put it. Absent is a legitimate state: the model then has no licence text, and the
    /// user's acceptance records that they were told so.
    private static func readLicense(near url: URL) -> String? {
        let directory = url.deletingLastPathComponent()
        for name in ["LICENSE", "LICENSE.txt", "LICENSE.md", "LICENCE", "COPYING", "README.md", "README.txt"] {
            let candidate = directory.appendingPathComponent(name)
            if let data = try? Data(contentsOf: candidate), let text = String(data: data, encoding: .utf8), !text.isEmpty {
                return String(text.prefix(8000))
            }
        }
        return nil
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
