import Foundation
import Accelerate

public enum FaissIndexError: Error, CustomStringConvertible {
    case message(String)

    public var description: String {
        switch self {
        case let .message(text): return text
        }
    }
}

/// Little-endian cursor over an index file's bytes (FAISS serializes natively little-endian
/// on every platform it ships for).
private struct FaissReader {
    let data: Data
    var pos: Int = 0

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, self.pos + count <= self.data.count else {
            throw FaissIndexError.message("The retrieval index file is truncated.")
        }
        defer { self.pos += count }
        return self.data.subdata(in: self.pos ..< (self.pos + count))
    }

    mutating func int32() throws -> Int32 {
        let raw = try self.take(4)
        return raw.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
    }

    mutating func int64() throws -> Int64 {
        let raw = try self.take(8)
        return raw.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) }
    }

    mutating func byte() throws -> UInt8 {
        return try self.take(1).first ?? 0
    }

    mutating func float32() throws -> Float {
        let raw = try self.take(4)
        return raw.withUnsafeBytes { $0.loadUnaligned(as: Float.self) }
    }

    mutating func fourcc() throws -> String {
        let raw = try self.take(4)
        return String(decoding: [UInt8](raw), as: UTF8.self)
    }

    mutating func floats(_ count: Int) throws -> [Float] {
        let raw = try self.take(count * 4)
        return raw.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return [] }
            let floats = base.bindMemory(to: Float.self, capacity: count)
            return Array(UnsafeBufferPointer(start: floats, count: count))
        }
    }

    mutating func skip(_ count: Int64) throws {
        guard count >= 0, self.pos + Int(count) <= self.data.count else {
            throw FaissIndexError.message("The retrieval index file is truncated.")
        }
        self.pos += Int(count)
    }
}

/// An RVC retrieval index (FAISS IndexIVFFlat, L2 — or a flat index) held in memory: centroids,
/// per-cell vector ranges, the vectors grouped by cell, and their squared norms. Only the
/// shapes RVC actually writes are supported; anything else fails with a readable reason
/// instead of blending garbage.
public final class FaissIndex {
    public let dim: Int
    private let nlist: Int
    private let centroids: [Float]
    private let listStart: [Int]
    private let vectors: [Float]
    private let norms: [Float]

    public var count: Int {
        return self.listStart[self.nlist]
    }

    private init(dim: Int, nlist: Int, centroids: [Float], listStart: [Int], vectors: [Float]) {
        self.dim = dim
        self.nlist = nlist
        self.centroids = centroids
        self.listStart = listStart
        self.vectors = vectors
        var norms = [Float](repeating: 0, count: self.count)
        norms.withUnsafeMutableBufferPointer { normsPtr in
            vectors.withUnsafeBufferPointer { vectorsPtr in
                guard let normsBase = normsPtr.baseAddress, let vectorsBase = vectorsPtr.baseAddress else { return }
                for i in 0 ..< self.count {
                    var sum: Float = 0
                    vDSP_dotpr(vectorsBase + i * dim, 1, vectorsBase + i * dim, 1, &sum, vDSP_Length(dim))
                    normsBase[i] = sum
                }
            }
        }
        self.norms = norms
    }

    /// Blend retrieval results into HuBERT features in place, the RVC way: per frame, take the
    /// 8 nearest vectors among the 8 probed cells, weight by 1/dist², mix by `rate`.
    public func blend(feats: inout [Float], frames: Int, rate: Float) {
        guard rate > 0, frames > 0, feats.count >= frames * self.dim else { return }
        let k = 8
        let nprobe = 8
        var best = [Float](repeating: 0, count: k)
        var bestId = [Int](repeating: -1, count: k)
        var centroidDistances = [Float](repeating: 0, count: self.nlist)
        var accumulator = [Float](repeating: 0, count: self.dim)

        for frame in 0 ..< frames {
            let offset = frame * self.dim
            self.search(feats: feats, offset: offset, k: k, nprobe: nprobe, best: &best, bestId: &bestId, centroidDistances: &centroidDistances)
            for i in accumulator.indices {
                accumulator[i] = 0
            }
            var weightSum: Float = 0
            for j in 0 ..< k where bestId[j] >= 0 {
                let distance = max(best[j], 1e-6)
                let weight = 1.0 / (distance * distance)
                weightSum += weight
                let base = bestId[j] * self.dim
                for c in 0 ..< self.dim {
                    accumulator[c] += weight * self.vectors[base + c]
                }
            }
            if weightSum > 0 {
                for c in 0 ..< self.dim {
                    let retrieved = accumulator[c] / weightSum
                    feats[offset + c] = feats[offset + c] * (1 - rate) + retrieved * rate
                }
            }
        }
    }

    private func search(feats: [Float], offset: Int, k: Int, nprobe: Int, best: inout [Float], bestId: inout [Int], centroidDistances: inout [Float]) {
        for i in best.indices {
            best[i] = Float.greatestFiniteMagnitude
            bestId[i] = -1
        }
        var queryNorm: Float = 0
        feats.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            vDSP_dotpr(base + offset, 1, base + offset, 1, &queryNorm, vDSP_Length(self.dim))
        }

        let probes: [Int]
        if self.nlist == 1 {
            probes = [0]
        } else {
            for cell in 0 ..< self.nlist {
                let base = cell * self.dim
                var distance: Float = 0
                feats.withUnsafeBufferPointer { fBuffer in
                    self.centroids.withUnsafeBufferPointer { cBuffer in
                        guard let fBase = fBuffer.baseAddress, let cBase = cBuffer.baseAddress else { return }
                        var dot: Float = 0
                        vDSP_dotpr(fBase + offset, 1, cBase + base, 1, &dot, vDSP_Length(self.dim))
                        var centroidNorm: Float = 0
                        vDSP_dotpr(cBase + base, 1, cBase + base, 1, &centroidNorm, vDSP_Length(self.dim))
                        distance = queryNorm - 2 * dot + centroidNorm
                    }
                }
                centroidDistances[cell] = distance
            }
            let probeCount = min(nprobe, self.nlist)
            probes = centroidDistances.indices.sorted { centroidDistances[$0] < centroidDistances[$1] }.prefix(probeCount).map { $0 }
        }

        for cell in probes {
            for row in self.listStart[cell] ..< self.listStart[cell + 1] {
                var dot: Float = 0
                let base = row * self.dim
                feats.withUnsafeBufferPointer { fBuffer in
                    self.vectors.withUnsafeBufferPointer { vBuffer in
                        guard let fBase = fBuffer.baseAddress, let vBase = vBuffer.baseAddress else { return }
                        vDSP_dotpr(fBase + offset, 1, vBase + base, 1, &dot, vDSP_Length(self.dim))
                    }
                }
                let distance = queryNorm - 2 * dot + self.norms[row]
                if distance < best[k - 1] {
                    var slot = k - 1
                    while slot > 0 && best[slot - 1] > distance {
                        best[slot] = best[slot - 1]
                        bestId[slot] = bestId[slot - 1]
                        slot -= 1
                    }
                    best[slot] = distance
                    bestId[slot] = row
                }
            }
        }
    }

    // MARK: - Loading

    public static func load(url: URL) throws -> FaissIndex {
        guard let data = try? Data(contentsOf: url) else {
            throw FaissIndexError.message("The retrieval index could not be read.")
        }
        var reader = FaissReader(data: data)
        return try self.read(&reader)
    }

    private static func header(_ reader: inout FaissReader) throws -> (dim: Int, total: Int64) {
        let dim = Int(try reader.int32())
        let total = try reader.int64()
        _ = try reader.int64()
        _ = try reader.int64()
        _ = try reader.byte()
        let metric = try reader.int32()
        if metric > 1 {
            _ = try reader.float32()
        }
        return (dim, total)
    }

    private static func flatBody(_ reader: inout FaissReader, dim: Int, total: Int64) throws -> [Float] {
        let count = try reader.int64()
        let expected = Int64(dim) * total
        if count == expected || count == expected * 4 {
            return try reader.floats(Int(expected))
        }
        throw FaissIndexError.message("Unexpected vector data size (\(count)) in the retrieval index.")
    }

    private static func read(_ reader: inout FaissReader) throws -> FaissIndex {
        let code = try reader.fourcc()
        switch code {
        case "IxF2", "IxFl", "IxFI":
            let (dim, total) = try self.header(&reader)
            let vectors = try self.flatBody(&reader, dim: dim, total: total)
            return FaissIndex(dim: dim, nlist: 1, centroids: [Float](repeating: 0, count: dim), listStart: [0, Int(total)], vectors: vectors)
        case "IwFl":
            return try self.readIvfFlat(&reader)
        default:
            throw FaissIndexError.message("Unsupported retrieval index type (\(code)); only flat/IVF-flat RVC indexes are readable.")
        }
    }

    private static func readIvfFlat(_ reader: inout FaissReader) throws -> FaissIndex {
        let (dim, total) = try self.header(&reader)
        let nlist = Int(try reader.int64())
        _ = try reader.int64() // nprobe as written; search probes its own count
        let quantizerCode = try reader.fourcc()
        guard quantizerCode.hasPrefix("IxF") else {
            throw FaissIndexError.message("Unsupported index quantizer (\(quantizerCode)).")
        }
        let (quantizerDim, quantizerTotal) = try self.header(&reader)
        let centroids = try self.flatBody(&reader, dim: quantizerDim, total: quantizerTotal)
        let directMapType = try reader.byte()
        try reader.skip(try reader.int64() * 8)
        if directMapType == 2 {
            try reader.skip(try reader.int64() * 16)
        }
        let listsCode = try reader.fourcc()
        guard listsCode == "ilar" else {
            throw FaissIndexError.message("Unsupported inverted-list layout (\(listsCode)).")
        }
        let listCount = Int(try reader.int64())
        let codeSize = Int(try reader.int64())
        guard listCount == nlist, codeSize == dim * 4 else {
            throw FaissIndexError.message("This retrieval index is not a flat (float32) index and cannot be read.")
        }
        let kind = try reader.fourcc()
        let entryCount = Int(try reader.int64())
        var sizes = [Int](repeating: 0, count: nlist)
        if kind == "full" {
            for i in 0 ..< min(entryCount, nlist) {
                sizes[i] = Int(try reader.int64())
            }
        } else if kind == "sprs" {
            var i = 0
            while i < entryCount {
                let listIndex = Int(try reader.int64())
                let size = Int(try reader.int64())
                if listIndex >= 0 && listIndex < nlist {
                    sizes[listIndex] = size
                }
                i += 2
            }
        } else {
            throw FaissIndexError.message("Unknown inverted-list layout (\(kind)).")
        }
        var starts = [Int](repeating: 0, count: nlist + 1)
        for i in 0 ..< nlist {
            starts[i + 1] = starts[i] + sizes[i]
        }
        guard Int64(starts[nlist]) == total else {
            throw FaissIndexError.message("The retrieval index lists do not add up to its vector count.")
        }
        var vectors = [Float](repeating: 0, count: starts[nlist] * dim)
        for list in 0 ..< nlist where sizes[list] > 0 {
            let part = try reader.floats(sizes[list] * dim)
            vectors.replaceSubrange((starts[list] * dim) ..< (starts[list] * dim + part.count), with: part)
            try reader.skip(Int64(sizes[list]) * 8)
        }
        return FaissIndex(dim: dim, nlist: nlist, centroids: centroids, listStart: starts, vectors: vectors)
    }
}
