import Foundation
import VoiceStudioModelManager

/// The shared ONNX voice engine: the HuBERT content encoder and the RMVPE pitch estimator that
/// every converted `.pth` voice runs through. They are large (378 MB + 186 MB), identical for
/// every voice, and have nothing device-specific in them, so instead of bloating the IPA with
/// half a gigabyte they are downloaded once, on the phone, from pinned upstream URLs and
/// verified against pinned SHA-256 hashes before use. A partial or corrupt download never
/// counts as ready: both files must match their hashes.
public enum VoiceEngineStore {
    public static let hubertURLString = "https://huggingface.co/NaruseMioShirakana/MoeSS-SUBModel/resolve/main/vec-768-layer-12.onnx"
    public static let hubertSHA256 = "b3886e7dff1495cda514f94f4680a7b1261e05d6929f5c764cdb17934b413c2a"
    public static let hubertByteSize: Int64 = 377_655_729

    public static let rmvpeURLString = "https://huggingface.co/Scicom-intl/rmvpe-onnx/resolve/main/rmvpe.onnx"
    public static let rmvpeSHA256 = "648e1a7bf3795f39498841d35c2a100ab4997c045e7d5ed555b02aef0f3dfa32"
    public static let rmvpeByteSize: Int64 = 185_845_903

    public static var directory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return support.appendingPathComponent("voice-studio/engine", isDirectory: true)
    }

    public static var hubertURL: URL {
        return self.directory.appendingPathComponent("hubert.onnx")
    }

    public static var rmvpeURL: URL {
        return self.directory.appendingPathComponent("rmvpe.onnx")
    }

    // Readiness is a size check: hashing 563 MB every time the settings screen opens would
    // stall it. The full SHA-256 runs once, when a download finishes, before the file counts.
    public static func isHubertReady() -> Bool {
        return self.fileSize(at: self.hubertURL) == self.hubertByteSize
    }

    public static func isRmvpeReady() -> Bool {
        return self.fileSize(at: self.rmvpeURL) == self.rmvpeByteSize
    }

    private static func fileSize(at url: URL) -> Int64 {
        return ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil) ?? -1
    }

    public static func isReady() -> Bool {
        return self.isHubertReady() && self.isRmvpeReady()
    }

    /// Both engine URLs when the verified files are in place, nil otherwise.
    public static func readyFiles() -> (hubertURL: URL, rmvpeURL: URL)? {
        guard self.isReady() else { return nil }
        return (self.hubertURL, self.rmvpeURL)
    }

    public static func matchesHash(at url: URL, expected: String) -> Bool {
        guard let digest = self.sha256(of: url) else { return false }
        return digest.caseInsensitiveCompare(expected) == .orderedSame
    }

    public static func sha256(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var context = SHA256Context()
        while true {
            let chunk = (try? handle.read(upToCount: 1 << 20)) ?? Data()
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
