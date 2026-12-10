import Foundation
import OpusBinding

/// The two directions of the voice-message codec, wrapped so the rest of Voice Studio never has to
/// think about Ogg pages or Opus packets.
///
/// Telegram records voice messages as Opus-in-Ogg at 48 kHz mono 16-bit (see
/// `ManagedAudioRecorderContext`), and the only decoder already in the tree is `OggOpusReader`,
/// which nothing else uses. Encoding goes through `TGOggOpusWriter`, the very writer the recorder
/// uses, so a re-encoded message is byte-format-compatible with one Telegram would have produced.
public enum OggOpusCodecError: Error, Equatable {
    /// The file could not be opened as an Ogg/Opus stream.
    case unreadable
    /// Decoding stopped before the expected number of samples arrived.
    case truncated
    /// The encoder refused to start (a previous encode on the same writer, or a bad frame size).
    case encodeFailed
    /// Encoding produced no bytes at all.
    case emptyOutput
}

public struct DecodedAudio {
    /// Mono, non-interleaved float samples normalised to -1...1.
    public var samples: [Float]
    /// The rate the source stream declared. Voice messages are 48 kHz; anything else is resampled
    /// by the caller, never here.
    public let sampleRate: Double

    public init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
    }

    public var duration: Double {
        guard self.sampleRate > 0 else { return 0 }
        return Double(self.samples.count) / self.sampleRate
    }
}

public enum OggOpusCodec {
    /// The rate Telegram records and expects back.
    public static let voiceMessageSampleRate: Double = 48000
    /// `frame_size` the writer is configured for: 20 ms at 48 kHz. Feeding it anything is fine (it
    /// buffers), but this is the granularity it emits, and what the recorder feeds it.
    public static let encoderFrameSamples = 960
    /// Bitrate the recorder uses (`30 * 1024`). Matching it keeps file sizes in line with stock
    /// Telegram, which matters because the receiver's download cost is the user's data plan.
    public static let encoderBitrate = 30 * 1024

    /// Decode an Ogg/Opus byte stream to float mono samples.
    ///
    /// The reader is opened on a temp file because `OggOpusReader` only takes a path; the file is
    /// removed on every exit path.
    public static func decode(data: Data, sampleRate: Double = voiceMessageSampleRate) throws -> DecodedAudio {
        guard !data.isEmpty else {
            return DecodedAudio(samples: [], sampleRate: sampleRate)
        }

        let fileManager = FileManager.default
        let path = NSTemporaryDirectory() + "voice-studio-decode-\(UInt64.random(in: 0 ... UInt64.max)).ogg"
        guard fileManager.createFile(atPath: path, contents: data) else {
            throw OggOpusCodecError.unreadable
        }
        defer {
            try? fileManager.removeItem(atPath: path)
        }

        guard let reader = OggOpusReader(path: path) else {
            throw OggOpusCodecError.unreadable
        }

        // `op_read` returns samples read per channel; for mono that is frames. Read in 20 ms
        // blocks until it reports end-of-stream (0) or an error (< 0).
        let block = encoderFrameSamples
        var samples: [Float] = []
        var pcm = [Int16](repeating: 0, count: block)
        while true {
            let read = pcm.withUnsafeMutableBufferPointer { pointer -> Int32 in
                guard let base = pointer.baseAddress else { return -1 }
                return reader.read(base, bufSize: Int32(block))
            }
            if read < 0 {
                throw OggOpusCodecError.truncated
            }
            if read == 0 {
                break
            }
            samples.reserveCapacity(samples.count + Int(read))
            for i in 0 ..< Int(read) {
                samples.append(Float(pcm[i]) / 32768.0)
            }
        }

        return DecodedAudio(samples: samples, sampleRate: sampleRate)
    }

    /// Encode float mono samples back to Ogg/Opus bytes in the format Telegram sends.
    ///
    /// This is a full re-encode, not a remux: the input has already been through the effect chain,
    /// so its samples no longer match the original packets.
    public static func encode(samples: [Float], sampleRate: Double = voiceMessageSampleRate) throws -> Data {
        guard !samples.isEmpty else {
            // An empty encode is still a valid (silent) stream — the caller decides whether an
            // empty voice message is sendable at all.
            return try encodeEmpty()
        }

        let item = TGDataItem()
        let writer = TGOggOpusWriter()
        guard writer.begin(with: item) else {
            throw OggOpusCodecError.encodeFailed
        }

        // The writer buffers internally up to `frame_size`, so it accepts arbitrary chunk sizes.
        // Feeding it in 20 ms slices bounds peak memory for a long recording.
        let chunk = encoderFrameSamples
        var int16Buffer = [Int16](repeating: 0, count: chunk)
        var index = 0
        while index < samples.count {
            let count = min(chunk, samples.count - index)
            for i in 0 ..< count {
                let clamped = min(max(samples[index + i], -1.0), 1.0)
                int16Buffer[i] = Int16(clamped * 32767.0)
            }
            let byteCount = count * MemoryLayout<Int16>.size
            // `writeFrame` takes a byte pointer, and the buffer holds `Int16`; rebound rather than
            // cast so the pointer type matches what the Objective-C signature imports as.
            let written = int16Buffer.withUnsafeMutableBufferPointer { pointer -> Bool in
                guard let base = pointer.baseAddress else { return false }
                return base.withMemoryRebound(to: UInt8.self, capacity: byteCount) { bytes -> Bool in
                    writer.writeFrame(bytes, frameByteCount: UInt(byteCount))
                }
            }
            if !written {
                throw OggOpusCodecError.encodeFailed
            }
            index += count
        }

        guard writer.writeFrame(nil, frameByteCount: 0) else {
            throw OggOpusCodecError.encodeFailed
        }

        guard let data = item.data(), !data.isEmpty else {
            throw OggOpusCodecError.emptyOutput
        }
        return data
    }

    private static func encodeEmpty() throws -> Data {
        let item = TGDataItem()
        let writer = TGOggOpusWriter()
        guard writer.begin(with: item), writer.writeFrame(nil, frameByteCount: 0) else {
            throw OggOpusCodecError.encodeFailed
        }
        guard let data = item.data() else {
            throw OggOpusCodecError.emptyOutput
        }
        return data
    }

    /// Decode → `map` → encode, in one call. This is what the processing pipeline runs.
    public static func transform(data: Data, sampleRate: Double = voiceMessageSampleRate, _ map: (inout [Float], Double) -> Void) throws -> Data {
        var decoded = try self.decode(data: data, sampleRate: sampleRate)
        map(&decoded.samples, decoded.sampleRate)
        return try self.encode(samples: decoded.samples, sampleRate: sampleRate)
    }
}
