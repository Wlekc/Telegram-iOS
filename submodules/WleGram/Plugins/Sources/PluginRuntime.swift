import Foundation

public enum PluginEvent: String, Codable {
    case messageNew = "message_new"
    case messageEdited = "message_edited"
    case messageDeleted = "message_deleted"
    case fileDownloaded = "file_downloaded"
    case chatUpdated = "chat_updated"
}

public struct PluginAction: Codable, Equatable {
    public enum Kind: String, Codable {
        case log
    }
    public let type: Kind
    public let text: String
}

public struct PluginManifest: Codable, Equatable {
    public let name: String
    public let version: Int
    public let author: String
    public let enabled: Bool
    public let priority: Int
    public let events: [PluginEvent]
    public let actions: [PluginAction]
}

public enum PluginValidationError: Error {
    case oversizedFile
    case invalidManifest
    case duplicateName
    case tooManyPlugins
    case reentrantDispatch
}

public enum PluginLoader {
    public static func decode(_ data: Data) throws -> PluginManifest {
        guard data.count <= 65_536 else { throw PluginValidationError.oversizedFile }
        let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
        guard manifest.version == 1,
              !manifest.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              manifest.name.utf8.count <= 128,
              !manifest.author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              manifest.author.utf8.count <= 256,
              (-1000 ... 1000).contains(manifest.priority),
              !manifest.events.isEmpty, manifest.events.count <= 5,
              Set(manifest.events.map { $0.rawValue }).count == manifest.events.count,
              !manifest.actions.isEmpty, manifest.actions.count <= 16,
              manifest.actions.allSatisfy({ !$0.text.isEmpty && $0.text.utf8.count <= 4096 }) else {
            throw PluginValidationError.invalidManifest
        }
        return manifest
    }

    public static func loadFile(at url: URL) throws -> PluginManifest {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 65_537) ?? Data()
        return try self.decode(data)
    }
}

// Use on one serial queue. Handlers must not synchronously dispatch another event.
public final class PluginRuntime {
    private var plugins: [PluginManifest] = []
    private var dispatching = false

    public init() {}

    public func replace(files: [URL], onError: (URL, Error) -> Void) throws {
        guard !self.dispatching else { throw PluginValidationError.reentrantDispatch }
        guard files.count <= 64 else { throw PluginValidationError.tooManyPlugins }
        var loaded: [PluginManifest] = []
        var names = Set<String>()
        for file in files.sorted(by: { $0.path < $1.path }) {
            do {
                let plugin = try PluginLoader.loadFile(at: file)
                guard names.insert(plugin.name).inserted else { throw PluginValidationError.duplicateName }
                loaded.append(plugin)
            } catch {
                onError(file, error)
            }
        }
        self.plugins = loaded.sorted {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            return $0.name < $1.name
        }
    }

    public func dispatch(_ event: PluginEvent, handler: (String, PluginAction) throws -> Void, onError: (String, Error) -> Void) throws {
        guard !self.dispatching else { throw PluginValidationError.reentrantDispatch }
        self.dispatching = true
        defer { self.dispatching = false }
        for plugin in self.plugins where plugin.enabled && plugin.events.contains(event) {
            do {
                for action in plugin.actions {
                    try handler(plugin.name, action)
                }
            } catch {
                onError(plugin.name, error)
            }
        }
    }
}
