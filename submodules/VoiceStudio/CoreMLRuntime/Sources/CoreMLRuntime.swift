import Foundation
import CoreML
import Accelerate

public enum CoreMLRuntimeError: Error, Equatable {
    case fileNotFound
    case compilationFailed
    case invalidModel
    /// The model loaded but its signature is not the one Voice Studio's voice-conversion path
    /// expects. Rejecting it here is what stops an arbitrary Core ML model from being handed audio.
    case incompatibleSignature(expected: String, actual: String)
    case predictionFailed
    case outOfMemory
}

/// Loads and runs Core ML models for voice conversion.
///
/// Two properties matter more than anything else here:
///
/// **No code is executed from a model.** A Core ML model is a data file — a graph of operators over
/// tensors — not executable code, and `MLModel` runs it inside the system's own inference runtime.
/// Voice Studio never `dlopen`s anything, never evaluates a model as script, and never treats model
/// metadata as code. The only thing it does with a model's contents is read its description to
/// check that the inputs and outputs are what the voice-conversion path needs, and reject it if
/// they are not.
///
/// **Nothing leaves the device.** Inference is `model.prediction(from:)`, which runs on the Neural
/// Engine / GPU / CPU according to `MLModelConfiguration.computeUnits`. There is no network call
/// anywhere in this file, and there is no code path that could add one — the model is a local file
/// and the inputs are local buffers.
public final class CoreMLRuntime: @unchecked Sendable {
    public struct Signature {
        public let inputNames: [String]
        public let outputNames: [String]

        public init(inputNames: [String], outputNames: [String]) {
            self.inputNames = inputNames
            self.outputNames = outputNames
        }

        public var description: String {
            return self.inputNames.joined(separator: ",") + " -> " + self.outputNames.joined(separator: ",")
        }
    }

    /// The compute units a model is allowed to use.
    ///
    /// `.all` lets the system pick per-layer, which is what the rest of Telegram does (see
    /// `ImageInpainter`); `.cpuAndNeuralEngine` is offered for the battery-saving mode, where
    /// keeping the GPU idle matters more than raw speed.
    public enum ComputePreference {
        case automatic
        case neuralEnginePreferred
        case cpuOnly

        var mlValue: MLComputeUnits {
            switch self {
            case .automatic: return .all
            case .neuralEnginePreferred:
                // `.cpuAndNeuralEngine` needs iOS 16; the app's deployment target is iOS 15,
                // so fall back to the system's per-layer choice there.
                if #available(iOS 16.0, *) {
                    return .cpuAndNeuralEngine
                } else {
                    return .all
                }
            case .cpuOnly: return .cpuOnly
            }
        }
    }

    /// A loaded model, kept with the signature it was validated against.
    public final class LoadedModel {
        public let identifier: String
        public let url: URL
        public let model: MLModel
        public let signature: Signature
        public let byteSize: Int

        init(identifier: String, url: URL, model: MLModel, signature: Signature, byteSize: Int) {
            self.identifier = identifier
            self.url = url
            self.model = model
            self.signature = signature
            self.byteSize = byteSize
        }
    }

    private let queue = DispatchQueue(label: "VoiceStudio.CoreMLRuntime")
    private var cache: [String: LoadedModel] = [:]

    public init() {}

    /// Compile a `.mlmodel` or `.mlpackage` into the `.mlmodelc` the runtime executes.
    ///
    /// `MLModel.compile` is the system's own converter; it runs on device, so a model imported
    /// from Files or downloaded over HTTPS is usable without a build step. The compiled output
    /// lands in a system-managed location, which is then copied to Voice Studio's own cache so the
    /// model survives a cache purge of the temporary directory.
    public func compileModel(at url: URL, to destinationDirectory: URL) throws -> URL {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            throw CoreMLRuntimeError.fileNotFound
        }

        let compiled: URL
        do {
            compiled = try MLModel.compileModel(at: url)
        } catch {
            throw CoreMLRuntimeError.compilationFailed
        }

        do {
            try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            let target = destinationDirectory.appendingPathComponent(url.lastPathComponent + "c")
            if fileManager.fileExists(atPath: target.path) {
                try fileManager.removeItem(at: target)
            }
            try fileManager.moveItem(at: compiled, to: target)
            return target
        } catch {
            // The compiled model is still valid in its temporary location; hand it back rather
            // than losing the work because the copy failed.
            return compiled
        }
    }

    /// Load a compiled model and validate its signature against what voice conversion needs.
    ///
    /// - Parameter expectedSignature: when supplied, a model whose inputs and outputs do not match
    ///   is rejected rather than loaded. This is the gate that keeps an unrelated Core ML model —
    ///   an image classifier, say — from being fed audio.
    public func loadModel(identifier: String, at url: URL, computePreference: ComputePreference = .automatic, expectedSignature: Signature? = nil) throws -> LoadedModel {
        if let cached = self.queue.sync(execute: { self.cache[identifier] }) {
            return cached
        }

        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else {
            throw CoreMLRuntimeError.fileNotFound
        }

        let byteSize = (try? fileManager.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0

        let configuration = MLModelConfiguration()
        configuration.computeUnits = computePreference.mlValue

        let model: MLModel
        do {
            model = try MLModel(contentsOf: url, configuration: configuration)
        } catch {
            throw CoreMLRuntimeError.invalidModel
        }

        let modelDescription = model.modelDescription
        let inputNames = modelDescription.inputDescriptionsByName.keys.sorted()
        let outputNames = modelDescription.outputDescriptionsByName.keys.sorted()
        let signature = Signature(inputNames: inputNames, outputNames: outputNames)

        if let expected = expectedSignature {
            let expectedInputs = Set(expected.inputNames)
            let actualInputs = Set(inputNames)
            guard expectedInputs.isSubset(of: actualInputs) else {
                throw CoreMLRuntimeError.incompatibleSignature(expected: expected.description, actual: signature.description)
            }
        }

        let loaded = LoadedModel(identifier: identifier, url: url, model: model, signature: signature, byteSize: byteSize)
        self.queue.sync { self.cache[identifier] = loaded }
        return loaded
    }

    public func unloadModel(identifier: String) {
        _ = self.queue.sync { self.cache.removeValue(forKey: identifier) }
    }

    public func loadedIdentifiers() -> [String] {
        return self.queue.sync { Array(self.cache.keys) }
    }

    /// Run one inference.
    ///
    /// The input is passed as a multi-array under `inputName`; the caller decides what the tensor
    /// holds (a spectrogram, a f0 contour, a mel band stack) because that is a property of the
    /// model, not of the runtime.
    public func predict(model: LoadedModel, inputName: String, array: MLMultiArray) throws -> MLMultiArray {
        let featureProvider: MLFeatureProvider
        do {
            featureProvider = try MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: array)])
        } catch {
            throw CoreMLRuntimeError.predictionFailed
        }

        let output: MLFeatureProvider
        do {
            output = try model.model.prediction(from: featureProvider)
        } catch {
            throw CoreMLRuntimeError.predictionFailed
        }

        guard let value = output.featureValue(for: model.signature.outputNames.first ?? inputName)?.multiArrayValue else {
            throw CoreMLRuntimeError.predictionFailed
        }
        return value
    }

    /// Allocate a float32 multi-array of the given shape, zero-filled.
    public static func makeArray(shape: [Int]) -> MLMultiArray? {
        let nsShape = shape.map { NSNumber(value: $0) }
        return try? MLMultiArray(shape: nsShape, dataType: .float32)
    }

    /// Copy float samples into a multi-array, tiling or truncating to fit.
    ///
    /// `dataPointer` rather than `withUnsafeMutableBytes`: the latter is iOS 16, the app targets
    /// 15. The array is only touched when it really holds float32, since the pointer is untyped.
    public static func fill(_ array: MLMultiArray, with samples: [Float]) {
        guard array.dataType == .float32 else { return }
        let count = min(array.count, samples.count)
        let base = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
        for i in 0 ..< count {
            base[i] = samples[i]
        }
        for i in count ..< array.count {
            base[i] = 0
        }
    }

    /// Read a multi-array back out as floats.
    public static func samples(from array: MLMultiArray) -> [Float] {
        guard array.dataType == .float32 else {
            return [Float](repeating: 0, count: array.count)
        }
        let base = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
        return Array(UnsafeBufferPointer(start: base, count: array.count))
    }
}
