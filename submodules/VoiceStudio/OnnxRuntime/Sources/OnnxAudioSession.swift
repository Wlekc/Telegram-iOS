import Foundation
import VoiceStudioOnnxRuntimeWrapper

public enum OnnxRuntimeError: Error, Equatable {
    case loadFailed(String)
    case unsupported(String)
    case inferenceFailed(String)
}

/// One ONNX session, created for a single conversion and destroyed right after. Nothing about
/// this type is shared between recordings: there is no cache, no resident model, and creating
/// two of these at once is the caller's bug to avoid (the processing pipeline is serial).
public final class OnnxAudioSession: @unchecked Sendable {
    private var session: UnsafeMutablePointer<VSOnnxSession>?

    /// Graph input names, captured at load so callers can decide what else to feed (f0).
    public let inputNames: [String]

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
        names.reserveCapacity(Int(max(count, 0)))
        if count > 0 {
            for index in 0 ..< count {
                names.append(String(cString: vs_onnx_session_input_name(created, index)))
            }
        }
        self.inputNames = names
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
}
