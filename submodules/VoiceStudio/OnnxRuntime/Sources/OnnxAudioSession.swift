import Foundation
import VoiceStudioOnnxRuntimeWrapper

public enum OnnxRuntimeError: Error, Equatable {
    case loadFailed(String)
    case unsupported(String)
    case inferenceFailed(String)
}

extension OnnxRuntimeError: LocalizedError {
    /// The associated message is the runtime's own wording (shape mismatches,
    /// missing inputs). Without this conformance `localizedDescription`
    /// collapses to a generic "operation couldn't be completed" and the
    /// actual failure reason is lost for in-app diagnostics.
    public var errorDescription: String? {
        switch self {
        case let .loadFailed(message), let .unsupported(message), let .inferenceFailed(message):
            return message
        }
    }
}

/// One named tensor for a generic multi-input run (HuBERT features, the RVC generator, ...).
/// The data is borrowed by the runtime for the duration of the run only.
public enum OnnxTensorInput {
    case f32(name: String, data: [Float], shape: [Int])
    case i64(name: String, data: [Int64], shape: [Int])

    var name: String {
        switch self {
        case .f32(let name, _, _), .i64(let name, _, _):
            return name
        }
    }
}

public struct OnnxRunOutput {
    public let samples: [Float]
    public let shape: [Int]

    public init(samples: [Float], shape: [Int]) {
        self.samples = samples
        self.shape = shape
    }
}

/// One ONNX session, created for a single conversion and destroyed right after. Nothing about
/// this type is shared between recordings: there is no cache, no resident model, and creating
/// two of these at once is the caller's bug to avoid (the processing pipeline is serial).
public final class OnnxAudioSession: @unchecked Sendable {
    // The C session is an incomplete struct type Swift cannot name; OpaquePointer is its
    // imported form for every function signature in the wrapper header.
    private var session: OpaquePointer?

    /// Graph input names, captured at load so callers can decide what else to feed (f0).
    public let inputNames: [String]
    /// Declared input shapes at load (parallel to `inputNames`, -1 = dynamic dimension).
    /// Only the rank is relied on by callers; dimensions beyond the fourth are truncated.
    public let inputShapes: [[Int]]

    public init(modelURL: URL) throws {
        var error: UnsafeMutablePointer<CChar>?
        let created = vs_onnx_session_create(modelURL.path, &error)
        guard let created = created else {
            let message = error.map { String(cString: $0) } ?? "unknown load error"
            if let error = error {
                vs_onnx_free_string(error)
            }
            throw OnnxRuntimeError.loadFailed(message)
        }
        self.session = created
        let count = vs_onnx_session_input_count(created)
        var names: [String] = []
        var shapes: [[Int]] = []
        names.reserveCapacity(Int(max(count, 0)))
        shapes.reserveCapacity(Int(max(count, 0)))
        if count > 0 {
            for index in 0 ..< count {
                names.append(String(cString: vs_onnx_session_input_name(created, index)))
                var shape = [Int64](repeating: 0, count: 4)
                let rank = shape.withUnsafeMutableBufferPointer { vs_onnx_session_input_shape(created, index, $0.baseAddress) }
                let stored = Int(min(max(rank, 0), 4))
                shapes.append(Array(shape.prefix(stored)).map { Int($0) })
            }
        }
        self.inputNames = names
        self.inputShapes = shapes
    }

    deinit {
        if let session = self.session {
            vs_onnx_session_destroy(session)
        }
    }

    /// Run one waveform (mono float32) through the graph. `f0` feeds the frame-rate pitch
    /// input when the graph has one; it is ignored otherwise. Throws with the runtime's own
    /// message on any failure — callers treat a throw as "send the original".
    public func run(samples: [Float], f0: [Float]? = nil) throws -> [Float] {
        guard let session = self.session, !samples.isEmpty else {
            throw OnnxRuntimeError.inferenceFailed("session is not loaded or input is empty")
        }
        var output: UnsafeMutablePointer<Float>?
        var outputCount: Int64 = 0
        var error: UnsafeMutablePointer<CChar>?
        let status: Int32 = samples.withUnsafeBufferPointer { audioBuffer in
            if let f0 = f0, !f0.isEmpty {
                return f0.withUnsafeBufferPointer { f0Buffer in
                    vs_onnx_session_run(
                        session,
                        audioBuffer.baseAddress,
                        Int64(samples.count),
                        f0Buffer.baseAddress,
                        Int64(f0.count),
                        &output,
                        &outputCount,
                        &error
                    )
                }
            }
            return vs_onnx_session_run(
                session,
                audioBuffer.baseAddress,
                Int64(samples.count),
                nil,
                0,
                &output,
                &outputCount,
                &error
            )
        }
        if status != 0 {
            let message = error.map { String(cString: $0) } ?? "inference failed with status \(status)"
            if let error = error {
                vs_onnx_free_string(error)
            }
            if status == 2 {
                throw OnnxRuntimeError.unsupported(message)
            }
            throw OnnxRuntimeError.inferenceFailed(message)
        }
        guard let output = output, outputCount >= 0 else {
            throw OnnxRuntimeError.inferenceFailed("model produced no audio")
        }
        defer { vs_onnx_free_samples(output) }
        return Array(UnsafeBufferPointer(start: output, count: Int(outputCount)))
    }

    /// Run the graph with named tensor inputs and read back the first float32 output plus its
    /// shape. Used for the HuBERT/RMVPE/generator graphs whose inputs are not a bare waveform.
    public func run(inputs: [OnnxTensorInput]) throws -> OnnxRunOutput {
        guard let session = self.session, !inputs.isEmpty else {
            throw OnnxRuntimeError.inferenceFailed("session is not loaded or no inputs given")
        }
        guard let run = vs_onnx_run_create(session) else {
            throw OnnxRuntimeError.inferenceFailed("could not create the run object")
        }
        defer { vs_onnx_run_destroy(run) }

        for input in inputs {
            switch input {
            case let .f32(name, data, shape):
                let shape64 = shape.map { Int64($0) }
                data.withUnsafeBufferPointer { dataPtr in
                    shape64.withUnsafeBufferPointer { shapePtr in
                        vs_onnx_run_add_f32(run, name, dataPtr.baseAddress, shapePtr.baseAddress, Int32(shape.count))
                    }
                }
            case let .i64(name, data, shape):
                let shape64 = shape.map { Int64($0) }
                data.withUnsafeBufferPointer { dataPtr in
                    shape64.withUnsafeBufferPointer { shapePtr in
                        vs_onnx_run_add_i64(run, name, dataPtr.baseAddress, shapePtr.baseAddress, Int32(shape.count))
                    }
                }
            }
        }

        var output: UnsafeMutablePointer<Float>?
        var outputCount: Int64 = 0
        var outputShape = [Int64](repeating: 0, count: 4)
        var outputRank: Int32 = 0
        var error: UnsafeMutablePointer<CChar>?
        let status: Int32 = outputShape.withUnsafeMutableBufferPointer { shapePtr in
            vs_onnx_run_execute(run, &output, &outputCount, shapePtr.baseAddress, &outputRank, &error)
        }
        if status != 0 {
            let message = error.map { String(cString: $0) } ?? "inference failed with status \(status)"
            if let error = error {
                vs_onnx_free_string(error)
            }
            if status == 2 {
                throw OnnxRuntimeError.unsupported(message)
            }
            throw OnnxRuntimeError.inferenceFailed(message)
        }
        guard let output = output, outputCount >= 0 else {
            throw OnnxRuntimeError.inferenceFailed("model produced no output")
        }
        defer { vs_onnx_free_samples(output) }
        let samples = Array(UnsafeBufferPointer(start: output, count: Int(outputCount)))
        let rank = Int(min(max(outputRank, 0), 4))
        return OnnxRunOutput(samples: samples, shape: Array(outputShape.prefix(rank)).map { Int($0) })
    }
}
