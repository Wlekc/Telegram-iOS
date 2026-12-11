import Foundation
import ZipArchive

/// Errors surfaced to the user when a `.pth` cannot be converted. Every message is written for
/// the person who picked the file, not for a debugger.
public enum PthConversionError: Error, CustomStringConvertible {
    case message(String)

    public var description: String {
        switch self {
        case let .message(text): return text
        }
    }
}

// MARK: - Pickle VM (restricted)

/// A tensor description recovered from the pickle stream: where its bytes live in the archive,
/// at what element offset, and with what shape. No tensor data is read by the header parse.
public struct PthTensorInfo {
    public var storageKey: String
    public var dtype: String
    public var offset: Int64
    public var size: [Int]
    public var stride: [Int64]

    public var numel: Int {
        return self.size.reduce(1) { $0 * $1 }
    }

    public var isContiguous: Bool {
        var expected: Int64 = 1
        for index in self.size.indices.reversed() {
            if self.size[index] != 1 && self.stride[index] != expected {
                return false
            }
            expected *= Int64(self.size[index])
        }
        return true
    }
}

public struct PthHeader {
    public var tensors: [String: PthTensorInfo]
    public var config: [PickleValue]?
    public var sr: String?
    public var version: String?
    public var f0: Int?
}

/// The values the restricted pickle VM can produce. Torch's `data.pkl` for a plain state dict
/// needs only the opcodes implemented below; anything else is rejected rather than executed —
/// a pickle stream is a program, and this interpreter maps it to inert data for the handful of
/// calls a checkpoint actually makes (`_rebuild_tensor_v2`, `_rebuild_parameter`, `OrderedDict`),
/// returning null for every other callable so unknown globals degrade to "not a tensor".
public indirect enum PickleValue {
    case null
    case mark
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case bytes([UInt8])
    case list([PickleValue])
    case dict([(PickleValue, PickleValue)])
    case global(module: String, name: String)
    case storage(dtype: String, key: String, numel: Int64)
    case tensor(PthTensorInfo)
}

private final class PickleVM {
    private let bytes: [UInt8]
    private var pos: Int = 0
    private var stack: [PickleValue] = []
    private var memo: [Int: PickleValue] = [:]

    init(_ data: Data) {
        self.bytes = [UInt8](data)
    }

    private func error(_ message: String) -> PthConversionError {
        return .message("Unreadable .pth checkpoint (\(message) at byte \(self.pos - 1)).")
    }

    private func u8() throws -> UInt8 {
        guard self.pos < self.bytes.count else { throw self.error("unexpected end of data.pkl") }
        defer { self.pos += 1 }
        return self.bytes[self.pos]
    }

    private func take(_ count: Int) throws -> [UInt8] {
        guard count >= 0, self.pos + count <= self.bytes.count else { throw self.error("unexpected end of data.pkl") }
        defer { self.pos += count }
        return Array(self.bytes[self.pos ..< (self.pos + count)])
    }

    private func i32() throws -> Int32 {
        let raw = try self.take(4)
        let value = Int32(raw[0]) | (Int32(raw[1]) << 8) | (Int32(raw[2]) << 16) | (Int32(raw[3]) << 24)
        return value
    }

    private func longN(_ count: Int) throws -> Int64 {
        guard count >= 0 else { throw self.error("bad long length") }
        let raw = try self.take(count)
        var value: Int64 = 0
        for i in 0 ..< count {
            value |= Int64(raw[i]) << (8 * i)
        }
        if count >= 1 && count <= 7 && (raw[count - 1] & 0x80) != 0 {
            value |= (-1) << (8 * count)
        }
        return value
    }

    private func string(_ count: Int) throws -> String {
        let raw = try self.take(count)
        return String(decoding: raw, as: UTF8.self)
    }

    private func line() throws -> String {
        var end = self.pos
        while end < self.bytes.count && self.bytes[end] != 0x0A {
            end += 1
        }
        guard end < self.bytes.count else { throw self.error("unterminated text line") }
        let raw = Array(self.bytes[self.pos ..< end])
        self.pos = end + 1
        return String(decoding: raw, as: UTF8.self)
    }

    private func pop() throws -> PickleValue {
        guard let value = self.stack.popLast() else { throw self.error("stack underflow") }
        return value
    }

    private func popMark() throws -> [PickleValue] {
        var index = self.stack.count - 1
        while index >= 0 {
            if case .mark = self.stack[index] {
                let items = Array(self.stack[(index + 1)...])
                self.stack.removeSubrange(index...)
                return items
            }
            index -= 1
        }
        throw self.error("MARK not found")
    }

    private func top() throws -> PickleValue {
        guard let value = self.stack.last else { throw self.error("stack underflow") }
        return value
    }

    private func replaceTop(with value: PickleValue) throws {
        guard !self.stack.isEmpty else { throw self.error("stack underflow") }
        self.stack[self.stack.count - 1] = value
    }

    func run() throws -> PickleValue {
        while true {
            let op = try self.u8()
            switch op {
            case 0x80: // PROTO
                _ = try self.u8()
            case 0x95: // FRAME
                _ = try self.take(8)
            case 0x2E: // STOP '.'
                return try self.pop()
            case 0x28: // MARK '('
                self.stack.append(.mark)
            case 0x30: // POP '0'
                _ = try self.pop()
            case 0x32: // DUP '2'
                self.stack.append(try self.top())
            case 0x4E: // NONE 'N'
                self.stack.append(.null)
            case 0x88:
                self.stack.append(.bool(true))
            case 0x89:
                self.stack.append(.bool(false))
            case 0x4B: // BININT1 'K'
                self.stack.append(.int(Int64(try self.u8())))
            case 0x4D: // BININT2 'M'
                let lo = Int64(try self.u8())
                let hi = Int64(try self.u8())
                self.stack.append(.int(lo | (hi << 8)))
            case 0x4A: // BININT 'J'
                self.stack.append(.int(Int64(try self.i32())))
            case 0x8A: // LONG1
                self.stack.append(.int(try self.longN(Int(try self.u8()))))
            case 0x8B: // LONG4
                self.stack.append(.int(try self.longN(Int(try self.i32()))))
            case 0x47: // BINFLOAT 'G'
                let raw = try self.take(8)
                var bits: UInt64 = 0
                for byte in raw {
                    bits = (bits << 8) | UInt64(byte)
                }
                self.stack.append(.double(Double(bitPattern: bits)))
            case 0x58, 0x54: // BINUNICODE 'X', BINSTRING 'T'
                self.stack.append(.string(try self.string(Int(try self.i32()))))
            case 0x8C, 0x55: // SHORT_BINUNICODE, SHORT_BINSTRING 'U'
                self.stack.append(.string(try self.string(Int(try self.u8()))))
            case 0x42: // BINBYTES 'B'
                self.stack.append(.bytes(try self.take(Int(try self.i32()))))
            case 0x43: // SHORT_BINBYTES 'C'
                self.stack.append(.bytes(try self.take(Int(try self.u8()))))
            case 0x5D: // EMPTY_LIST ']'
                self.stack.append(.list([]))
            case 0x7D: // EMPTY_DICT '}'
                self.stack.append(.dict([]))
            case 0x29: // EMPTY_TUPLE ')'
                self.stack.append(.list([]))
            case 0x74: // TUPLE 't'
                self.stack.append(.list(try self.popMark()))
            case 0x85: // TUPLE1
                let value = try self.pop()
                self.stack.append(.list([value]))
            case 0x86: // TUPLE2
                let second = try self.pop()
                let first = try self.pop()
                self.stack.append(.list([first, second]))
            case 0x87: // TUPLE3
                let third = try self.pop()
                let second = try self.pop()
                let first = try self.pop()
                self.stack.append(.list([first, second, third]))
            case 0x61: // APPEND 'a'
                let value = try self.pop()
                let topValue = try self.top()
                guard case let .list(copiedList) = topValue else { throw self.error("APPEND to non-list") }
                var list = copiedList
                list.append(value)
                try self.replaceTop(with: .list(list))
            case 0x65: // APPENDS 'e'
                let items = try self.popMark()
                let topValue = try self.top()
                guard case let .list(copiedList) = topValue else { throw self.error("APPENDS to non-list") }
                var list = copiedList
                list.append(contentsOf: items)
                try self.replaceTop(with: .list(list))
            case 0x73: // SETITEM 's'
                let value = try self.pop()
                let key = try self.pop()
                let topValue = try self.top()
                guard case let .dict(copiedDict) = topValue else { throw self.error("SETITEM on non-dict") }
                var dict = copiedDict
                dict.append((key, value))
                try self.replaceTop(with: .dict(dict))
            case 0x75: // SETITEMS 'u'
                let items = try self.popMark()
                let topValue = try self.top()
                guard case let .dict(copiedDict) = topValue else { throw self.error("SETITEMS on non-dict") }
                var dict = copiedDict
                var index = 0
                while index + 1 < items.count {
                    dict.append((items[index], items[index + 1]))
                    index += 2
                }
                try self.replaceTop(with: .dict(dict))
            case 0x71: // BINPUT 'q'
                let index = Int(try self.u8())
                self.memo[index] = try self.top()
            case 0x72: // BINPUT4 'r'
                let index = Int(try self.i32())
                self.memo[index] = try self.top()
            case 0x94: // MEMOIZE
                self.memo[self.memo.count] = try self.top()
            case 0x68: // BINGET 'h'
                self.stack.append(self.memo[Int(try self.u8())] ?? .null)
            case 0x6A: // LONG_BINGET 'j'
                self.stack.append(self.memo[Int(try self.i32())] ?? .null)
            case 0x63: // GLOBAL 'c'
                let module = try self.line()
                let name = try self.line()
                self.stack.append(.global(module: module, name: name))
            case 0x93: // STACK_GLOBAL
                let name = try self.popString()
                let module = try self.popString()
                self.stack.append(.global(module: module, name: name))
            case 0x52, 0x81: // REDUCE 'R', NEWOBJ
                let args = try self.popList()
                let function = try self.pop()
                self.stack.append(self.reduce(function, args))
            case 0x62: // BUILD 'b': object state, discarded — the rebuilt object below stays.
                _ = try self.pop()
            case 0x51: // PERSID 'Q'
                let pid = try self.pop()
                self.stack.append(self.persistent(pid))
            default:
                throw self.error(String(format: "unsupported pickle opcode 0x%02x", op))
            }
        }
    }

    private func popString() throws -> String {
        guard case let .string(value) = try self.pop() else { throw self.error("expected a string") }
        return value
    }

    private func popList() throws -> [PickleValue] {
        guard case let .list(value) = try self.pop() else { throw self.error("expected a tuple/list") }
        return value
    }

    private func int64(_ value: PickleValue) -> Int64 {
        switch value {
        case let .int(number): return number
        case let .double(number): return Int64(number)
        case let .bool(flag): return flag ? 1 : 0
        default: return 0
        }
    }

    private func reduce(_ function: PickleValue, _ args: [PickleValue]) -> PickleValue {
        guard case let .global(_, name) = function else { return .null }
        switch name {
        case "OrderedDict":
            return .dict([])
        case "_rebuild_tensor_v2", "_rebuild_tensor":
            guard args.count >= 4, case let .storage(dtype, key, _) = args[0],
                  case let .list(sizeValues) = args[2],
                  case let .list(strideValues) = args[3] else {
                return .null
            }
            return .tensor(PthTensorInfo(
                storageKey: key,
                dtype: dtype,
                offset: self.int64(args[1]),
                size: sizeValues.map { Int(self.int64($0)) },
                stride: strideValues.map { self.int64($0) }
            ))
        case "_rebuild_parameter":
            return args.first ?? .null
        default:
            return .null
        }
    }

    private func persistent(_ pid: PickleValue) -> PickleValue {
        guard case let .list(items) = pid, items.count >= 5,
              case let .string(kind) = items[0], kind == "storage" else {
            return .null
        }
        var dtype = ""
        if case let .global(_, name) = items[1] {
            dtype = name
        }
        let key: String
        switch items[2] {
        case let .string(value): key = value
        case let .int(value): key = String(value)
        default: key = ""
        }
        return .storage(dtype: dtype, key: key, numel: self.int64(items[4]))
    }
}

private func pickleDictValue(_ pairs: [(PickleValue, PickleValue)], _ key: String) -> PickleValue? {
    for (candidate, value) in pairs {
        if case let .string(name) = candidate, name == key {
            return value
        }
    }
    return nil
}

private func pickleInt(_ value: PickleValue?) -> Int? {
    switch value {
    case let .int(number): return Int(number)
    case let .double(number): return Int(number)
    default: return nil
    }
}

private func pickleString(_ value: PickleValue?) -> String? {
    if case let .string(text) = value {
        return text
    }
    return nil
}

/// Parse `data.pkl` into tensor descriptions and checkpoint metadata. Tensor bytes are not
/// touched here — they are read later, one storage at a time.
public func parsePthHeader(dataPkl: Data) throws -> PthHeader {
    let root = try PickleVM(dataPkl).run()
    guard case let .dict(rootPairs) = root else {
        throw PthConversionError.message("This .pth file is unreadable (its index is not a dictionary).")
    }
    let weightsValue = pickleDictValue(rootPairs, "weight") ?? pickleDictValue(rootPairs, "model") ?? root
    guard case let .dict(weightPairs) = weightsValue else {
        throw PthConversionError.message("This .pth file has no readable weights dictionary.")
    }
    var tensors: [String: PthTensorInfo] = [:]
    for (key, value) in weightPairs {
        if case let .string(name) = key, case let .tensor(info) = value {
            tensors[name] = info
        }
    }
    var config: [PickleValue]?
    if case let .list(values) = pickleDictValue(rootPairs, "config") {
        config = values
    }
    return PthHeader(
        tensors: tensors,
        config: config,
        sr: pickleString(pickleDictValue(rootPairs, "sr")),
        version: pickleString(pickleDictValue(rootPairs, "version")),
        f0: pickleInt(pickleDictValue(rootPairs, "f0"))
    )
}

// MARK: - Tensor extraction

private func halfToFloat(_ bits: UInt16) -> Float {
    if bits == 0 {
        return 0
    }
    let sign: Float = (bits >> 15) != 0 ? -1 : 1
    let exponent = Int((bits >> 10) & 0x1F)
    let mantissa = Int(bits & 0x3FF)
    if exponent == 0 {
        return sign * Float(mantissa) * 5.9604645e-8
    }
    if exponent == 31 {
        return mantissa == 0 ? sign * Float.infinity : Float.nan
    }
    return sign * Float(bitPattern: UInt32((exponent + 112) << 23 | mantissa << 13))
}

/// Extract one contiguous tensor from its storage bytes as float32 values.
public func extractPthTensor(storageBytes: Data, tensor: PthTensorInfo) throws -> [Float] {
    guard tensor.isContiguous else {
        throw PthConversionError.message("A tensor in this checkpoint uses non-standard strides and cannot be converted.")
    }
    let count = tensor.numel
    let offset = Int(tensor.offset)
    guard count >= 0, offset >= 0 else {
        throw PthConversionError.message("A tensor in this checkpoint has invalid bounds.")
    }
    var output = [Float](repeating: 0, count: count)
    switch tensor.dtype {
    case "FloatStorage":
        let start = offset * 4
        guard start + count * 4 <= storageBytes.count else { throw PthConversionError.message("A tensor extends past its storage data.") }
        storageBytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let floats = base.bindMemory(to: Float.self, capacity: offset + count)
            for i in 0 ..< count {
                output[i] = floats[offset + i]
            }
        }
    case "HalfStorage":
        let start = offset * 2
        guard start + count * 2 <= storageBytes.count else { throw PthConversionError.message("A tensor extends past its storage data.") }
        storageBytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let halves = base.bindMemory(to: UInt16.self, capacity: (storageBytes.count / 2))
            for i in 0 ..< count {
                output[i] = halfToFloat(halves[offset + i])
            }
        }
    case "BFloat16Storage":
        let start = offset * 2
        guard start + count * 2 <= storageBytes.count else { throw PthConversionError.message("A tensor extends past its storage data.") }
        storageBytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let halves = base.bindMemory(to: UInt16.self, capacity: (storageBytes.count / 2))
            for i in 0 ..< count {
                output[i] = Float(bitPattern: UInt32(halves[offset + i]) << 16)
            }
        }
    case "DoubleStorage":
        let start = offset * 8
        guard start + count * 8 <= storageBytes.count else { throw PthConversionError.message("A tensor extends past its storage data.") }
        storageBytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let doubles = base.bindMemory(to: Double.self, capacity: count + offset)
            for i in 0 ..< count {
                output[i] = Float(doubles[offset + i])
            }
        }
    default:
        throw PthConversionError.message("This checkpoint contains a tensor type (\(tensor.dtype)) that cannot be converted.")
    }
    return output
}

// MARK: - Template manifest

public struct PthTemplate {
    public var id: String
    public var sampleRate: Int
    public var hop: Int
    public var totalBytes: Int64
    public var tensors: [String: (offset: Int64, numel: Int)]
    public var upsampleRates: [Int]

    public init(manifestURL: URL) throws {
        guard let data = try? Data(contentsOf: manifestURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tensorsObject = object["tensors"] as? [String: [String: Any]] else {
            throw PthConversionError.message("The bundled voice template \(manifestURL.lastPathComponent) is unreadable.")
        }
        self.id = object["id"] as? String ?? manifestURL.deletingPathExtension().lastPathComponent
        self.sampleRate = object["sr"] as? Int ?? 0
        self.hop = object["hop"] as? Int ?? 0
        self.totalBytes = (object["total_bytes"] as? NSNumber)?.int64Value ?? 0
        self.upsampleRates = (object["upsample_rates"] as? [Int]) ?? []
        var tensors: [String: (offset: Int64, numel: Int)] = [:]
        for (name, entry) in tensorsObject {
            tensors[name] = ((entry["offset"] as? NSNumber)?.int64Value ?? 0, (entry["numel"] as? NSNumber)?.intValue ?? 0)
        }
        self.tensors = tensors
    }
}

// MARK: - Converter

public enum PthConverter {
    /// Convert one RVC `.pth` checkpoint into a runnable voice directory:
    /// `model.onnx` (template graph) + `weights.bin` (the checkpoint's own tensors at the
    /// manifest offsets, weight-norm folded) + `voice.json` + optional `voice.index`.
    /// Only v2 checkpoints with f0 are supported, matching the templates that ship with the app.
    /// Throws `PthConversionError` with a user-readable reason; the destination directory is
    /// removed by the caller on failure.
    public static func convert(pthURL: URL, indexURL: URL?, destDir: URL, templatesDir: URL) throws -> (sampleRate: Int, hop: Int) {
        let fileManager = FileManager.default
        let unpackDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("voice-studio-pth-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? fileManager.removeItem(at: unpackDir) }

        guard SSZipArchive.unzipFile(atPath: pthURL.path, toDestination: unpackDir.path) else {
            throw PthConversionError.message("This file is not a readable .pth checkpoint.")
        }

        guard let dataPklURL = self.findFile(named: "data.pkl", under: unpackDir) else {
            throw PthConversionError.message("This .pth archive has no data.pkl; it is not a PyTorch checkpoint.")
        }
        guard let dataPkl = try? Data(contentsOf: dataPklURL), !dataPkl.isEmpty else {
            throw PthConversionError.message("This .pth checkpoint's index is empty or unreadable.")
        }
        let header = try parsePthHeader(dataPkl: dataPkl)

        if let version = header.version, version != "v2" {
            throw PthConversionError.message("Only RVC v2 checkpoints are supported on-device (this one reports version \(version)).")
        }
        if let f0 = header.f0, f0 != 1 {
            throw PthConversionError.message("This checkpoint was trained without pitch (f0), which the character voice needs.")
        }

        let sampleRate = try self.sampleRate(of: header)
        let templateId = "v2_\(sampleRate / 1000)k"
        let template = try PthTemplate(manifestURL: templatesDir.appendingPathComponent("\(templateId).json"))
        if let rates = self.configRates(header), !template.upsampleRates.isEmpty, rates != template.upsampleRates {
            throw PthConversionError.message("This checkpoint's generator architecture (\(rates)) does not match the bundled \(templateId) template (\(template.upsampleRates)).")
        }

        try fileManager.createDirectory(at: destDir, withIntermediateDirectories: true)
        let templateGraph = templatesDir.appendingPathComponent("\(templateId).onnx")
        guard fileManager.fileExists(atPath: templateGraph.path) else {
            throw PthConversionError.message("The bundled voice template \(templateId) is missing from the app.")
        }
        try fileManager.copyItem(at: templateGraph, to: destDir.appendingPathComponent("model.onnx"))

        let weightsURL = destDir.appendingPathComponent("weights.bin")
        guard fileManager.createFile(atPath: weightsURL.path, contents: nil) else {
            throw PthConversionError.message("Could not create the converted weights file.")
        }
        let handle = try FileHandle(forWritingTo: weightsURL)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(template.totalBytes))

        var needed: Set<String> = []
        for name in template.tensors.keys {
            if header.tensors[name] != nil {
                needed.insert(name)
            } else {
                needed.insert(name + "_g")
                needed.insert(name + "_v")
            }
        }

        var byStorage: [String: [(String, PthTensorInfo)]] = [:]
        for key in needed {
            guard let tensor = header.tensors[key] else { continue }
            byStorage[tensor.storageKey, default: []].append((key, tensor))
        }

        let storageURLs = self.storageURLs(under: unpackDir)
        var written: Set<String> = []
        var pendingG: [String: [Float]] = [:]
        var pendingV: [String: [Float]] = [:]

        func put(_ key: String, _ data: [Float]) throws {
            guard let entry = template.tensors[key] else { return }
            // A multi-speaker checkpoint's emb_g has one row per speaker; the template graph
            // has one speaker, so row 0 is the voice.
            let source = (key == "emb_g.weight" && data.count > entry.numel) ? Array(data.prefix(entry.numel)) : data
            guard source.count == entry.numel else {
                throw PthConversionError.message("Tensor \(key) has \(source.count) values but the template expects \(entry.numel).")
            }
            try handle.seek(toFileOffset: UInt64(entry.offset))
            let bytes = source.withUnsafeBytes { Data($0) }
            handle.write(contentsOf: bytes)
            written.insert(key)
        }

        for (storageKey, tensors) in byStorage {
            guard let storageURL = storageURLs[storageKey] else {
                throw PthConversionError.message("Storage \(storageKey) is missing from the checkpoint archive.")
            }
            let storageBytes = try Data(contentsOf: storageURL)
            for (key, tensor) in tensors {
                let values = try extractPthTensor(storageBytes: storageBytes, tensor: tensor)
                if template.tensors[key] != nil {
                    try put(key, values)
                } else if key.hasSuffix("_g") {
                    let base = String(key.dropLast(2))
                    if let v = pendingV.removeValue(forKey: base) {
                        try put(base, self.fuse(g: values, v: v))
                    } else {
                        pendingG[base] = values
                    }
                } else if key.hasSuffix("_v") {
                    let base = String(key.dropLast(2))
                    if let g = pendingG.removeValue(forKey: base) {
                        try put(base, self.fuse(g: g, v: values))
                    } else {
                        pendingV[base] = values
                    }
                }
            }
        }

        let missing = Array(template.tensors.keys.filter { !written.contains($0) }).sorted()
        guard missing.isEmpty else {
            throw PthConversionError.message("This checkpoint is missing required weights: \(missing.prefix(5).joined(separator: ", "))\(missing.count > 5 ? "…" : "").")
        }

        try handle.close()

        if let indexURL = indexURL {
            try? fileManager.copyItem(at: indexURL, to: destDir.appendingPathComponent("voice.index"))
        }
        let meta: [String: Any] = ["sr": template.sampleRate, "hop": template.hop]
        if let metaData = try? JSONSerialization.data(withJSONObject: meta) {
            try? metaData.write(to: destDir.appendingPathComponent("voice.json"))
        }
        return (template.sampleRate, template.hop)
    }

    private static func sampleRate(of header: PthHeader) throws -> Int {
        var candidate: String?
        if let sr = header.sr {
            candidate = sr
        } else if let last = header.config?.last {
            switch last {
            case let .string(text): candidate = text
            case let .int(number): candidate = String(number)
            default: break
            }
        }
        switch candidate {
        case "32k", "32000": return 32000
        case "40k", "40000": return 40000
        case "48k", "48000": return 48000
        default:
            throw PthConversionError.message("Could not tell this checkpoint's sample rate (got \(candidate ?? "none")); only 32k/40k/48k v2 models are supported.")
        }
    }

    private static func configRates(_ header: PthHeader) -> [Int]? {
        guard let config = header.config, config.count > 12, case let .list(values) = config[12] else { return nil }
        return values.map { value in
            switch value {
            case let .int(number): return Int(number)
            case let .double(number): return Int(number)
            default: return 0
            }
        }
    }

    /// Fold a weight-normalized pair: w[i] = v[i] * g[i] / ||v[i]||, norm over all axes but 0.
    private static func fuse(g: [Float], v: [Float]) -> [Float] {
        let d0 = g.count
        guard d0 > 0, v.count % d0 == 0 else { return v }
        let per = v.count / d0
        var output = [Float](repeating: 0, count: v.count)
        for i in 0 ..< d0 {
            var sum: Double = 0
            let base = i * per
            for j in 0 ..< per {
                let x = Double(v[base + j])
                sum += x * x
            }
            let scale = Float(Double(g[i]) / sqrt(max(sum, 1e-24)))
            for j in 0 ..< per {
                output[base + j] = v[base + j] * scale
            }
        }
        return output
    }

    private static func findFile(named name: String, under directory: URL) -> URL? {
        var found: URL?
        if let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil, options: [], errorHandler: nil) {
            for case let url as URL in enumerator {
                if url.lastPathComponent == name {
                    if found == nil || url.pathComponents.count < found!.pathComponents.count {
                        found = url
                    }
                }
            }
        }
        return found
    }

    private static func storageURLs(under directory: URL) -> [String: URL] {
        var result: [String: URL] = [:]
        if let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil, options: [], errorHandler: nil) {
            for case let url as URL in enumerator {
                if url.lastPathComponent != "data.pkl" {
                    result[url.lastPathComponent] = url
                }
            }
        }
        return result
    }
}
