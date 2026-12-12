import Foundation

public struct DeletedMessageRecord: Codable, Equatable {
    public var peerId: Int64
    public var peerTitle: String
    public var authorTitle: String
    public var namespace: Int32
    public var messageId: Int32
    public var timestamp: Int32
    public var text: String
    public var mediaKinds: [String]
    public var deletedAt: Int32?

    public init(peerId: Int64, peerTitle: String, authorTitle: String, namespace: Int32, messageId: Int32, timestamp: Int32, text: String, mediaKinds: [String], deletedAt: Int32? = nil) {
        self.peerId = peerId
        self.peerTitle = peerTitle
        self.authorTitle = authorTitle
        self.namespace = namespace
        self.messageId = messageId
        self.timestamp = timestamp
        self.text = text
        self.mediaKinds = mediaKinds
        self.deletedAt = deletedAt
    }

    public var key: DeletedMessageKey {
        return DeletedMessageKey(peerId: self.peerId, namespace: self.namespace, messageId: self.messageId)
    }
}

public struct DeletedMessageKey: Equatable, Hashable {
    public let peerId: Int64
    public let namespace: Int32
    public let messageId: Int32

    public init(peerId: Int64, namespace: Int32, messageId: Int32) {
        self.peerId = peerId
        self.namespace = namespace
        self.messageId = messageId
    }
}

/// Local cache of incoming messages received by this client, used to show
/// messages that were later deleted. Messages deleted before this client
/// received them cannot be reconstructed and are not promised here.
public final class DeletedMessageStore {
    private let directory: URL
    private let queue = DispatchQueue(label: "WleGram.DeletedMessageStore")
    private var records: [DeletedMessageRecord]?
    private let limit = 1000

    public init(directory: URL) {
        self.directory = directory
    }

    private var fileURL: URL {
        return self.directory.appendingPathComponent("deleted-messages.json")
    }

    public func allRecords() -> [DeletedMessageRecord] {
        return self.queue.sync { self.loadLocked() }
    }

    public func deletedRecords() -> [DeletedMessageRecord] {
        return self.queue.sync {
            self.loadLocked()
                .filter { $0.deletedAt != nil }
                .sorted {
                    if ($0.deletedAt ?? 0) != ($1.deletedAt ?? 0) {
                        return ($0.deletedAt ?? 0) > ($1.deletedAt ?? 0)
                    }
                    return $0.timestamp > $1.timestamp
                }
        }
    }

    public func recordIncoming(_ incoming: [DeletedMessageRecord]) {
        guard !incoming.isEmpty else {
            return
        }
        self.queue.sync {
            var records = self.loadLocked()
            var byKey: [DeletedMessageKey: Int] = [:]
            for (index, record) in records.enumerated() {
                byKey[record.key] = index
            }
            for record in incoming {
                if let index = byKey[record.key] {
                    var existing = records[index]
                    let deletedAt = existing.deletedAt
                    existing = record
                    existing.deletedAt = deletedAt
                    records[index] = existing
                } else {
                    byKey[record.key] = records.count
                    records.append(record)
                }
            }
            records.sort { $0.timestamp > $1.timestamp }
            if records.count > self.limit {
                records = Array(records.prefix(self.limit))
            }
            self.records = records
            self.persistLocked()
        }
    }

    public func markDeleted(keys: [DeletedMessageKey], at timestamp: Int32) {
        guard !keys.isEmpty else {
            return
        }
        self.queue.sync {
            var records = self.loadLocked()
            let keySet = Set(keys)
            var changed = false
            for index in records.indices where keySet.contains(records[index].key) {
                if records[index].deletedAt == nil {
                    records[index].deletedAt = timestamp
                    changed = true
                }
            }
            if changed {
                self.records = records
                self.persistLocked()
            }
        }
    }

    public func markDeletedGlobalIds(_ globalIds: [Int32], at timestamp: Int32) {
        guard !globalIds.isEmpty else {
            return
        }
        self.queue.sync {
            var records = self.loadLocked()
            let idSet = Set(globalIds)
            var changed = false
            for index in records.indices where idSet.contains(records[index].messageId) {
                if records[index].deletedAt == nil {
                    records[index].deletedAt = timestamp
                    changed = true
                }
            }
            if changed {
                self.records = records
                self.persistLocked()
            }
        }
    }

    public func clearDeleted() {
        self.queue.sync {
            let records = self.loadLocked().filter { $0.deletedAt == nil }
            self.records = records
            self.persistLocked()
        }
    }

    private func loadLocked() -> [DeletedMessageRecord] {
        if let records = self.records {
            return records
        }
        var loaded: [DeletedMessageRecord] = []
        if let data = try? Data(contentsOf: self.fileURL),
           let decoded = try? JSONDecoder().decode([DeletedMessageRecord].self, from: data) {
            loaded = decoded
        }
        self.records = loaded
        return loaded
    }

    private func persistLocked() {
        guard let records = self.records else {
            return
        }
        do {
            try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(records)
            try data.write(to: self.fileURL, options: [.atomic, .completeFileProtection])
        } catch {
            // The in-memory copy stays authoritative for this launch; the
            // next mutation retries persistence.
        }
    }
}
