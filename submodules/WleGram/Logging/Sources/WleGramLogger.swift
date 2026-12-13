import Foundation

/// One structured log line. JSON-lines on disk: one object per line, so the
/// file stays append-friendly and greppable without a database.
public struct WleGramLogEntry: Codable, Equatable {
    public var timestamp: Int32
    public var level: String
    public var category: String
    public var message: String

    public init(timestamp: Int32, level: String, category: String, message: String) {
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
    }
}

/// Bounded, thread-safe JSON-lines logger for WleGram modules.
///
/// Writes go through one serial queue. The active file rotates at
/// `maximumBytes`: `wlegram.log` becomes `wlegram.log.1` (previous `.1` is
/// replaced), so total on-disk size stays below ~2× the cap. Messages are
/// truncated, and nothing in here ever throws into callers: a failed write
/// is dropped silently because logging must not break the feature it logs.
public final class WleGramLogger {
    public let directory: URL
    public let maximumBytes: Int64
    private let queue = DispatchQueue(label: "WleGram.Logging")
    private let fileManager = FileManager.default

    public init(directory: URL, maximumBytes: Int64 = 512 * 1024) {
        self.directory = directory
        self.maximumBytes = maximumBytes
    }

    private var logURL: URL {
        return self.directory.appendingPathComponent("wlegram.log")
    }

    private var rotatedURL: URL {
        return self.directory.appendingPathComponent("wlegram.log.1")
    }

    public func log(level: String, category: String, message: String) {
        let entry = WleGramLogEntry(
            timestamp: Int32(Date().timeIntervalSince1970),
            level: level,
            category: category,
            message: String(message.prefix(2000))
        )
        self.queue.async { [weak self] in
            self?.append(entry)
        }
    }

    public func info(_ category: String, _ message: String) {
        self.log(level: "info", category: category, message: message)
    }

    public func warning(_ category: String, _ message: String) {
        self.log(level: "warning", category: category, message: message)
    }

    public func error(_ category: String, _ message: String) {
        self.log(level: "error", category: category, message: message)
    }

    /// Synchronously drain pending writes (tests, and callers that need the
    /// record on disk before doing something irreversible).
    public func flush() {
        self.queue.sync {}
    }

    /// Read back the current and rotated files as entries, oldest first.
    /// Unparseable lines are skipped.
    public func readEntries() -> [WleGramLogEntry] {
        return self.queue.sync {
            var entries: [WleGramLogEntry] = []
            for url in [self.rotatedURL, self.logURL] {
                guard let data = try? Data(contentsOf: url),
                      let text = String(data: data, encoding: .utf8) else {
                    continue
                }
                for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                    if let entry = try? JSONDecoder().decode(WleGramLogEntry.self, from: Data(line.utf8)) {
                        entries.append(entry)
                    }
                }
            }
            return entries
        }
    }

    public func clear() {
        self.queue.sync {
            try? self.fileManager.removeItem(at: self.logURL)
            try? self.fileManager.removeItem(at: self.rotatedURL)
        }
    }

    private func append(_ entry: WleGramLogEntry) {
        guard let line = try? JSONEncoder().encode(entry) else {
            return
        }
        var data = line
        data.append(0x0A)
        do {
            try self.fileManager.createDirectory(at: self.directory, withIntermediateDirectories: true)
            let currentSize: Int64
            if let attributes = try? self.fileManager.attributesOfItem(atPath: self.logURL.path),
               let size = attributes[.size] as? Int64 {
                currentSize = size
            } else {
                currentSize = 0
            }
            if currentSize > 0, currentSize + Int64(data.count) > self.maximumBytes {
                try? self.fileManager.removeItem(at: self.rotatedURL)
                try? self.fileManager.moveItem(at: self.logURL, to: self.rotatedURL)
            }
            if self.fileManager.fileExists(atPath: self.logURL.path) {
                let fileHandle = try FileHandle(forWritingTo: self.logURL)
                defer { try? fileHandle.close() }
                try fileHandle.seekToEnd()
                try fileHandle.write(contentsOf: data)
            } else {
                try data.write(to: self.logURL, options: [.atomic, .completeFileProtection])
            }
        } catch {
            // Logging never breaks the caller feature; drop the line.
        }
    }
}
