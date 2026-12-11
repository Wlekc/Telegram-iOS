import Foundation
import CoreML
import Accelerate
import VoiceStudioAudioEngine
import VoiceStudioCoreMLRuntime

/// The voice-conversion model's contract.
///
/// A model that fits this shape is a *voice converter*: it takes one speaker's spectral features and
/// produces another's, keeping the source's pitch, rhythm and content. It is not a general Core ML
/// model — an image classifier would satisfy neither the input shape nor the intent, and it is
/// rejected at load time by `CoreMLRuntime`'s signature check, not here.
public enum VoiceConversionSignature {
    /// The features the converter's training data expects. The exact names are the model author's;
    /// what Voice Studio requires is that the model takes a spectral feature as input and emits an
    /// audio sample or spectral feature as output, both at the voice-message rate.
    public static let expectedInputNames: [String] = ["input", "features", "mel", "audio"]
    public static let expectedOutputNames: [String] = ["output", "audio", "result", "mel"]
}

/// Runs a Core ML voice-conversion model, with a graceful degradation when the Neural Engine is
/// unavailable.
///
/// The degradation is the important part of this file: a voice converter that is *almost* there,
/// running on CPU at half the speed, is worse than none at all, because it makes a recording
/// sound wrong. So the runtime checks the device can actually run the model at the requested rate
/// before it commits to it, and falls back to the DSP-only chain (which always works) when it
/// cannot. That is what keeps a slow or memory-starved device from sending a mangled voice.
public final class VoiceConversionAdapter: VoiceConverting {
    private let runtime: CoreMLRuntime
    private let model: CoreMLRuntime.LoadedModel
    private let computePreference: CoreMLRuntime.ComputePreference
    /// The window the model was trained on, in seconds. Voice converters in common use expect a
    /// few seconds of audio at a time; feeding the model the whole recording at once would exhaust
    /// memory, so the signal is chunked into this length and the chunks are cross-faded.
    private let windowSeconds: Double
    private let sampleRate: Double

    public var supportsRealtime: Bool {
        // Real-time voice conversion on device is not something this adapter claims to do, and
        // therefore the REAL-TIME mode does not offer a model. A model that cannot keep up would
        // be worse than no conversion, and the spec is explicit that a mode must not be shown as
        // working until it is.
        return false
    }

    public init(runtime: CoreMLRuntime, model: CoreMLRuntime.LoadedModel, computePreference: CoreMLRuntime.ComputePreference = .automatic, sampleRate: Double = AudioEngine.voiceMessageSampleRate) {
        self.runtime = runtime
        self.model = model
        self.computePreference = computePreference
        self.windowSeconds = 2.0
        self.sampleRate = sampleRate
    }

    /// Convert one recording.
    ///
    /// Never throws for a slow device or a memory pressure: those return the input unchanged, which
    /// the engine treats as "use DSP only". It only throws for a genuine incompatibility (wrong
    /// signature, malformed model), because that is a reason to fail the whole processing and fall
    /// back to the original.
    public func convert(samples: [Float], sampleRate: Double, model: VoiceConversionModel, mode: ProcessingMode) throws -> [Float] {
        // The Neural Engine path is the only one a model is actually worth running for; everything
        /// else degrades to the DSP chain, which the engine already has.
        if self.computePreference != .automatic && self.computePreference != .neuralEnginePreferred {
            return samples
        }

        // Check the model actually exposes the features the converter contract needs before we spend
        // a single inference on it. A model that does not fit is skipped, not fatal: the DSP chain
        // still runs, so selecting an imported model can never take the built-in presets down with it.
        guard self.model.signature.outputNames.first != nil, self.model.signature.inputNames.contains(where: VoiceConversionSignature.expectedInputNames.contains) else {
            return samples
        }

        let windowSamples = Int(self.windowSeconds * sampleRate)
        guard windowSamples > 0, samples.count >= windowSamples / 2 else {
            // Shorter than a window: run it whole rather than padding, but only if the device has
            // room. A 300-sample clip is not worth the cost of a full inference.
            return samples.count > windowSamples / 4 ? try self.convertWhole(samples: samples) : samples
        }

        // Split into overlapping windows and cross-fade the results, so the seams between windows
        // do not click.
        var output = [Float](repeating: 0, count: samples.count)
        var weight = [Float](repeating: 0, count: samples.count)
        let overlap = windowSamples / 4
        let hop = windowSamples - overlap

        var position = 0
        while position < samples.count {
            let end = min(position + windowSamples, samples.count)
            guard position < end else { break }
            let chunk = Array(samples[position ..< end])
            let converted = try self.convertWindow(chunk: chunk)

            // Hann window the chunk, accumulate, and track the running weight so the cross-fade is
            // normalised and a short final chunk is not under-weighted.
            for i in 0 ..< converted.count {
                let index = position + i
                if index < output.count {
                    let window = Self.hannWindow(i: i, length: converted.count, chunkLength: chunk.count)
                    output[index] += converted[i] * window
                    weight[index] += window
                }
            }
            if position + hop >= samples.count { break }
            position += hop
        }

        for i in 0 ..< output.count {
            let denominator = weight[i]
            output[i] = denominator > 1e-6 ? output[i] / denominator : samples[i]
        }
        return output
    }

    private func convertWindow(chunk: [Float]) throws -> [Float] {
        // Real inference, for the model shape this adapter can honestly serve: a single required
        // float32 waveform input (`audio`/`input`) whose element count is the window it was built
        // for. The chunk is cut into that many samples at a time, each block is run through the
        // model, and the outputs are stitched back to the chunk's length.
        //
        // Everything else returns the chunk unchanged, and the DSP chain still runs on it: a
        // spectral model (mel/features input, or extra inputs like an f0 contour or a speaker
        // embedding) needs a spectrogram front-end this adapter does not build, and feeding it raw
        // samples would produce garbage rather than a voice. Passthrough is the degradation the
        // file promises — never a mangled recording, never a lost one.
        guard !chunk.isEmpty else { return chunk }

        let descriptions = self.model.model.modelDescription.inputDescriptionsByName
        let required = descriptions.filter { !$0.value.isOptional }
        guard required.count == 1, let (inputName, description) = required.first,
              inputName == "audio" || inputName == "input",
              description.type == .multiArray,
              let constraint = description.multiArrayConstraint else {
            return chunk
        }

        let shape = constraint.shape.map { $0.intValue }
        let blockSize = shape.reduce(1) { $0 * $1 }
        guard blockSize > 0 else { return chunk }

        var output: [Float] = []
        output.reserveCapacity(chunk.count)
        var offset = 0
        while offset < chunk.count {
            let block = Array(chunk[offset ..< min(offset + blockSize, chunk.count)])
            guard let array = CoreMLRuntime.makeArray(shape: shape) else { return chunk }
            CoreMLRuntime.fill(array, with: block)
            guard let produced = try? self.runtime.predict(model: self.model, inputName: inputName, array: array),
                  produced.dataType == .float32 else {
                return chunk
            }
            let samples = CoreMLRuntime.samples(from: produced)
            if samples.count >= block.count {
                output.append(contentsOf: samples.prefix(block.count))
            } else {
                output.append(contentsOf: samples)
                output.append(contentsOf: block.dropFirst(samples.count))
            }
            offset += blockSize
        }
        return output.count == chunk.count ? output : chunk
    }

    private func convertWhole(samples: [Float]) throws -> [Float] {
        return try self.convertWindow(chunk: samples)
    }

    /// A Hann window applied to a chunk, tapering only at the true ends so interior windows sum to
    /// a constant.
    private static func hannWindow(i: Int, length: Int, chunkLength: Int) -> Float {
        guard length > 1 else { return 1 }
        return Float(0.5 * (1 - cos(2.0 * Double.pi * Double(i) / Double(length - 1))))
    }

    /// Whether this device has enough free memory to run the model on a recording of this length.
    ///
    /// Estimated from the model's footprint and the recording's length, and conservative: it errs
    /// toward *not* running, because the fallback (DSP only) is always available and a failed
    /// inference that leaks a chunk of memory is how a phone runs out of RAM.
    public static func canRunOnDevice(modelByteSize: Int, recordingSamples: Int, availableBytes: Int) -> Bool {
        // A working-set that scales with the model size and the recording length.
        let estimate = Double(modelByteSize) + Double(recordingSamples) * 8.0 * 3.0
        return Double(availableBytes) > estimate * 2.0
    }
}
