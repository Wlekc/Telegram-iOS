import Foundation

public struct StoredPlugin: Equatable {
    public let manifest: PluginManifest
    public let fileName: String

    public init(manifest: PluginManifest, fileName: String) {
        self.manifest = manifest
        self.fileName = fileName
    }
}

public struct PluginFileFailure: Equatable {
    public let fileName: String
    public let reason: String

    public init(fileName: String, reason: String) {
        self.fileName = fileName
        self.reason = reason
    }
}

public struct PluginListResult: Equatable {
    public let plugins: [StoredPlugin]
    public let failures: [PluginFileFailure]

    public init(plugins: [StoredPlugin], failures: [PluginFileFailure]) {
        self.plugins = plugins
        self.failures = failures
    }
}

public enum PluginStoreError: Error, Equatable {
    case duplicateName
    case pluginNotFound
    case tooManyPlugins
}

/// File-backed storage for declarative JSON plugins.
///
/// The store only manages files inside its own directory. It validates a
/// plugin before importing it, and a failed import leaves the store
/// unchanged. Event dispatch stays in `PluginRuntime`.
public final class PluginStore {
    public let directory: URL
    private let fileManager: FileManager

    public init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    public func ensureDirectory() throws {
        try self.fileManager.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    public func listPlugins() -> PluginListResult {
        do {
            try self.ensureDirectory()
        } catch {
            return PluginListResult(plugins: [], failures: [PluginFileFailure(fileName: ".", reason: error.localizedDescription)])
        }
        let files = self.candidateFiles()
        var plugins: [StoredPlugin] = []
        var failures: [PluginFileFailure] = []
        var names = Set<String>()
        for file in files {
            do {
                let manifest = try PluginLoader.loadFile(at: file)
                guard names.insert(manifest.name).inserted else {
                    failures.append(PluginFileFailure(fileName: file.lastPathComponent, reason: "duplicateName"))
                    continue
                }
                plugins.append(StoredPlugin(manifest: manifest, fileName: file.lastPathComponent))
            } catch {
                failures.append(PluginFileFailure(fileName: file.lastPathComponent, reason: Self.reason(for: error)))
            }
        }
        plugins.sort {
            if $0.manifest.priority != $1.manifest.priority {
                return $0.manifest.priority > $1.manifest.priority
            }
            return $0.manifest.name < $1.manifest.name
        }
        return PluginListResult(plugins: plugins, failures: failures)
    }

    public func pluginURLs() -> [URL] {
        return self.listPlugins().plugins.map { self.directory.appendingPathComponent($0.fileName) }
    }

    public func importPlugin(from sourceURL: URL) throws -> StoredPlugin {
        try self.ensureDirectory()
        guard self.candidateFiles().count < 64 else {
            throw PluginStoreError.tooManyPlugins
        }
        let manifest = try PluginLoader.loadFile(at: sourceURL)
        let existing = self.listPlugins()
        guard !existing.plugins.contains(where: { $0.manifest.name == manifest.name }) else {
            throw PluginStoreError.duplicateName
        }
        let fileName = self.uniqueFileName(for: sourceURL)
        let destination = self.directory.appendingPathComponent(fileName)
        try self.fileManager.copyItem(at: sourceURL, to: destination)
        return StoredPlugin(manifest: manifest, fileName: fileName)
    }

    public func setEnabled(_ enabled: Bool, name: String) throws -> StoredPlugin {
        try self.ensureDirectory()
        guard let stored = self.listPlugins().plugins.first(where: { $0.manifest.name == name }) else {
            throw PluginStoreError.pluginNotFound
        }
        let current = stored.manifest
        let updated = PluginManifest(
            name: current.name,
            version: current.version,
            author: current.author,
            enabled: enabled,
            priority: current.priority,
            events: current.events,
            actions: current.actions
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(updated)
        let url = self.directory.appendingPathComponent(stored.fileName)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        return StoredPlugin(manifest: updated, fileName: stored.fileName)
    }

    public func deletePlugin(name: String) throws {
        try self.ensureDirectory()
        guard let stored = self.listPlugins().plugins.first(where: { $0.manifest.name == name }) else {
            throw PluginStoreError.pluginNotFound
        }
        try self.fileManager.removeItem(at: self.directory.appendingPathComponent(stored.fileName))
    }

    private func candidateFiles() -> [URL] {
        guard let urls = try? self.fileManager.contentsOfDirectory(
            at: self.directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func uniqueFileName(for sourceURL: URL) -> String {
        let stem = sourceURL.deletingPathExtension().lastPathComponent
        var sanitized = ""
        sanitized.reserveCapacity(stem.count)
        for scalar in stem.unicodeScalars {
            if scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_") {
                sanitized.unicodeScalars.append(scalar)
            } else {
                sanitized.append("-")
            }
        }
        while sanitized.contains("--") {
            sanitized = sanitized.replacingOccurrences(of: "--", with: "-")
        }
        sanitized = sanitized.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if sanitized.isEmpty {
            sanitized = "plugin"
        }
        var candidate = sanitized + ".json"
        var suffix = 2
        while self.fileManager.fileExists(atPath: self.directory.appendingPathComponent(candidate).path) {
            candidate = sanitized + "-" + String(suffix) + ".json"
            suffix += 1
        }
        return candidate
    }

    private static func reason(for error: Error) -> String {
        switch error {
        case PluginValidationError.oversizedFile:
            return "oversizedFile"
        case PluginValidationError.invalidManifest:
            return "invalidManifest"
        case PluginValidationError.duplicateName:
            return "duplicateName"
        case PluginValidationError.tooManyPlugins:
            return "tooManyPlugins"
        case PluginValidationError.reentrantDispatch:
            return "reentrantDispatch"
        case is DecodingError:
            return "invalidJSON"
        default:
            return error.localizedDescription
        }
    }
}
