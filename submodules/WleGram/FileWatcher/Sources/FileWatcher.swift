import Foundation

public struct FileSnapshotEntry: Equatable {
    public var name: String
    public var size: Int64
    public var modifiedTimestamp: Int32
    /// Stable per-file identity across renames within one volume
    /// (device + inode). Empty when the snapshot source cannot provide one.
    public var identity: String

    public init(name: String, size: Int64, modifiedTimestamp: Int32, identity: String = "") {
        self.name = name
        self.size = size
        self.modifiedTimestamp = modifiedTimestamp
        self.identity = identity
    }
}

public enum FileChangeEvent: Equatable {
    case created(name: String)
    case modified(name: String)
    case deleted(name: String)
    case moved(from: String, to: String)

    public var name: String {
        switch self {
        case let .created(name), let .modified(name), let .deleted(name):
            return name
        case let .moved(_, to):
            return to
        }
    }
}

/// Pure diff between two directory snapshots. The caller owns polling or
/// `DispatchSource` plumbing; this type only decides what changed.
///
/// Rename detection needs identities: an entry present under a new name
/// with the same non-empty identity as a vanished entry is a move, not a
/// delete+create pair. `ignoredNames` is the anti-loop filter: names the
/// client itself just wrote produce no events.
public enum FileWatcherDiff {
    public static func diff(previous: [FileSnapshotEntry], current: [FileSnapshotEntry], ignoredNames: Set<String> = []) -> [FileChangeEvent] {
        var events: [FileChangeEvent] = []
        let previousByName = Dictionary(previous.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let currentByName = Dictionary(current.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })

        func isIgnored(_ name: String) -> Bool {
            return ignoredNames.contains(name)
        }

        // Moves first, so renamed files are not also reported as delete+create.
        var movedFrom = Set<String>()
        var movedTo = Set<String>()
        let previousByIdentity = Dictionary(
            previous.compactMap { entry -> (String, FileSnapshotEntry)? in
                guard !entry.identity.isEmpty else { return nil }
                return (entry.identity, entry)
            },
            uniquingKeysWith: { first, _ in first }
        )
        for entry in current where previousByName[entry.name] == nil {
            guard !entry.identity.isEmpty,
                  let previousEntry = previousByIdentity[entry.identity],
                  previousByName[previousEntry.name] != nil,
                  currentByName[previousEntry.name] == nil,
                  !isIgnored(entry.name),
                  !isIgnored(previousEntry.name) else {
                continue
            }
            events.append(.moved(from: previousEntry.name, to: entry.name))
            movedFrom.insert(previousEntry.name)
            movedTo.insert(entry.name)
        }

        for entry in current {
            if movedTo.contains(entry.name) || isIgnored(entry.name) {
                continue
            }
            if let previousEntry = previousByName[entry.name] {
                if previousEntry.size != entry.size || previousEntry.modifiedTimestamp != entry.modifiedTimestamp {
                    events.append(.modified(name: entry.name))
                }
            } else {
                events.append(.created(name: entry.name))
            }
        }

        for entry in previous where currentByName[entry.name] == nil && !movedFrom.contains(entry.name) && !isIgnored(entry.name) {
            events.append(.deleted(name: entry.name))
        }

        return events
    }

    /// Events sorted by kind then name, for deterministic hook execution.
    public static func sorted(_ events: [FileChangeEvent]) -> [FileChangeEvent] {
        func rank(_ event: FileChangeEvent) -> Int {
            switch event {
            case .created: return 0
            case .modified: return 1
            case .moved: return 2
            case .deleted: return 3
            }
        }
        return events.sorted {
            let leftRank = rank($0)
            let rightRank = rank($1)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return $0.name < $1.name
        }
    }
}

public enum FileSnapshot {
    /// Snapshot one directory level (no recursion). Hidden files are skipped.
    /// Unreadable entries are skipped rather than failing the whole scan.
    public static func take(directory: URL, fileManager: FileManager = .default) -> [FileSnapshotEntry] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var entries: [FileSnapshotEntry] = []
        for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true,
                  let attributes = try? fileManager.attributesOfItem(atPath: url.path) else {
                continue
            }
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let modified = (attributes[.modificationDate] as? Date).map { Int32($0.timeIntervalSince1970) } ?? 0
            var identity = ""
            if let systemNumber = attributes[.systemNumber] as? NSNumber,
               let fileNumber = attributes[.fileSystemFileNumber] as? NSNumber {
                identity = "\(systemNumber.int64Value):\(fileNumber.int64Value)"
            }
            entries.append(FileSnapshotEntry(
                name: url.lastPathComponent,
                size: size,
                modifiedTimestamp: modified,
                identity: identity
            ))
        }
        return entries
    }
}
