import Foundation
import Accelerate
import os
import VoiceStudioOnnxRuntime
import VoiceStudioProcessing
import VoiceStudioAudioEngine

private let rvcOnnxLog = Logger(subsystem: "WleGram", category: "RVCOnnx")

/// Runs a recording through an ONNX character-voice graph.
///
/// The safety shape matters more than the inference shape:
///
/// * the session is created inside `convert` and destroyed before it returns — no model is
///   resident between recordings, and two conversations can never share one;
/// * the recording is cut into segments of at most 30 seconds with a 1-second crossfade, so
///   joins do not click and one inference never sees a whole long recording;
/// * a rough memory estimate (samples + model weights) refuses the conversion up front
///   instead of jetsamming mid-flight;
/// * every failure returns nil, and the processor then sends the original bytes. A model that
///   does not fit this runner (extra required inputs, non-float output, ...) is a nil here,
///   never a crash and never mangled audio.
public enum RVCOnnxConverter {
    /// Why the last `convert` returned nil, in plain words for in-app display
    /// (the device has no console log reader without a Mac). Cleared at the
    /// start of every conversion; processing is serialized by the processor,
    /// so a plain static is sufficient here.
    public private(set) static var lastFailureReason: String?

    /// Longest stretch handed to the graph in one inference, in seconds.
    public static let segmentSeconds: Double = 30
    /// Crossfade length at segment joins, in seconds.
    public static let overlapSeconds: Double = 1
    /// Refuse when samples + weights estimate past this. iPhone 15 Pro Max has 8 GB; the
    /// budget is sized so the app, the decoded buffers and the graph fit comfortably inside it.
    /// The estimate counts the weights twice (graph file plus runtime copies/activations),
    /// not three times: the exported full-pipeline graph carries HuBERT+RMVPE weights and a
    /// triple count refused real models before any inference ran.
    public static let memoryBudgetBytes: Int64 = 2_000_000_000

    public static func convert(samples input: [Float], sampleRate: Double, request: CharacterModelRequest) -> [Float]? {
        self.lastFailureReason = nil
        guard !input.isEmpty else {
            self.lastFailureReason = "пустая запись"
            rvcOnnxLog.error("empty input")
            return nil
        }
        guard FileManager.default.fileExists(atPath: request.modelURL.path) else {
            self.lastFailureReason = "файл модели не найден (\(request.modelURL.lastPathComponent))"
            rvcOnnxLog.error("model file missing: \(request.modelURL.lastPathComponent, privacy: .public)")
            return nil
        }

        let modelBytes: Int64 = (try? FileManager.default.attributesOfItem(atPath: request.modelURL.path)[.size] as? Int64) ?? 0
        let estimatedBytes = Int64(input.count) * 8 + modelBytes * 2
        guard estimatedBytes < self.memoryBudgetBytes else {
            self.lastFailureReason = "модель не помещается в память (файл \(modelBytes / 1_000_000) МБ, нужно ~\(estimatedBytes / 1_000_000) МБ)"
            rvcOnnxLog.error("memory refusal: modelBytes=\(modelBytes, privacy: .public) samples=\(input.count, privacy: .public) estimated=\(estimatedBytes, privacy: .public)")
            return nil
        }

        var session: OnnxAudioSession?
        do {
            session = try OnnxAudioSession(modelURL: request.modelURL)
        } catch {
            self.lastFailureReason = "не удалось загрузить модель: \(error.localizedDescription)"
            rvcOnnxLog.error("session create failed: \(String(describing: error), privacy: .public)")
            return nil
        }
        defer { session = nil }
        guard session != nil else { return nil }

        var synthesizerFeatureDim: Int?
        var synthesizerStaticFrames = 0
        var synthesizerShapesSummary = ""
        switch VoiceGraphFormat.detect(inputNames: session!.inputNames, inputShapes: session!.inputShapes) {
        case .waveform:
            break
        case let .synthesizer(featureDim, staticFrames, hasPitch, hasPitchf):
            if !hasPitch || !hasPitchf {
                self.lastFailureReason = "модель без высоты тона не поддерживается (нужны входы pitch и pitchf)"
                rvcOnnxLog.error("synthesizer graph without pitch inputs")
                return nil
            }
            guard let hubertURL = request.hubertURL, FileManager.default.fileExists(atPath: hubertURL.path) else {
                self.lastFailureReason = "синтезаторной модели нужна базовая модель HuBERT: импортируйте в Настройки → Voice Studio → Basic Models"
                rvcOnnxLog.error("synthesizer graph without HuBERT basic model")
                return nil
            }
            synthesizerFeatureDim = featureDim
            // Effective static frame count: exports often freeze the pitch
            // inputs (pitchf/pitch) while leaving phone dynamic, and the
            // pitch encoder's traced resizes then only accept that length.
            // Prefer pitchf, then pitch, then phone.
            func staticTimeDim(_ name: String) -> Int {
                guard let index = session!.inputNames.firstIndex(of: name),
                      session!.inputShapes.indices.contains(index),
                      session!.inputShapes[index].count >= 2,
                      session!.inputShapes[index][1] > 0 else {
                    return 0
                }
                return session!.inputShapes[index][1]
            }
            let effectiveStatic = [staticTimeDim("pitchf"), staticTimeDim("pitch"), staticFrames].first(where: { $0 > 0 }) ?? 0
            synthesizerStaticFrames = effectiveStatic
            synthesizerShapesSummary = zip(session!.inputNames, session!.inputShapes)
                .map { "\($0)=\($1)" }
                .joined(separator: " ")
            // Destroy the inspection session: the chain below loads HuBERT
            // and the synthesizer one at a time, never together.
            session = nil
        case let .unsupported(inputs):
            self.lastFailureReason = "неподдерживаемый граф (входы: \(inputs.joined(separator: ", ")))"
            rvcOnnxLog.error("unsupported graph inputs: \(inputs.joined(separator: ", "), privacy: .public)")
            return nil
        }

        let needsF0 = synthesizerFeatureDim == nil && (session?.inputNames.contains(where: { ["f0", "pitchf", "pitch", "f0_fine"].contains($0) }) ?? false)
        let f0Track: [Float]? = needsF0 ? PitchTracker.track(samples: input, sampleRate: sampleRate) : nil

        let segment = max(1, Int(sampleRate * self.segmentSeconds))
        let overlap = min(segment / 2, max(1, Int(sampleRate * self.overlapSeconds)))

        func convertChunk(_ chunk: [Float], chunkStart: Int) -> [Float]? {
            if let featureDim = synthesizerFeatureDim {
                return convertChunkSynthesizer(chunk, featureDim: featureDim, staticFrames: synthesizerStaticFrames)
            }
            var f0Slice: [Float]?
            if let f0Track = f0Track {
                // 10 ms frames: map the chunk's time span onto the matching f0 range.
                let framesPerSecond = 100.0
                let startFrame = Int(Double(chunkStart) / sampleRate * framesPerSecond)
                let frameCount = Int(Double(chunk.count) / sampleRate * framesPerSecond) + 1
                let from = min(max(startFrame, 0), f0Track.count)
                let to = min(from + frameCount, f0Track.count)
                f0Slice = from < to ? Array(f0Track[from ..< to]) : []
                if let slice = f0Slice, !slice.isEmpty {
                    let transpose = powf(2.0, request.pitchSemitones / 12.0)
                    f0Slice = slice.map { $0 > 0 ? $0 * transpose : $0 }
                }
            }
            let produced: [Float]
            do {
                produced = try session!.run(samples: chunk, f0: f0Slice)
            } catch {
                RVCOnnxConverter.lastFailureReason = "модель отвергла запись (\(chunk.count) сэмплов, \(Int(sampleRate)) Гц): \(error.localizedDescription)"
                rvcOnnxLog.error("inference failed chunk=\(chunk.count, privacy: .public) rate=\(sampleRate, privacy: .public): \(String(describing: error), privacy: .public)")
                return nil
            }
            if produced.count == chunk.count {
                return produced
            } else if produced.count > chunk.count {
                return Array(produced.prefix(chunk.count))
            } else {
                return produced + [Float](repeating: 0, count: chunk.count - produced.count)
            }
        }

        /// Synthesizer-only chain for one chunk: resample to 16 kHz, HuBERT
        /// features, F0 track, RVC pitch conversion, synthesizer run, then
        /// back to the chunk's own rate. Sessions are loaded and destroyed
        /// one at a time inside this function (HuBERT first, then the
        /// synthesizer), so peak memory holds a single graph plus buffers.
        func convertChunkSynthesizer(_ chunk: [Float], featureDim: Int, staticFrames: Int) -> [Float]? {
            func fail(_ reason: String) -> [Float]? {
                RVCOnnxConverter.lastFailureReason = reason
                rvcOnnxLog.error("synthesizer chain failed: \(reason, privacy: .public)")
                return nil
            }
            guard let hubertURL = request.hubertURL else {
                return fail("нужна базовая модель HuBERT: импортируйте в Настройки → Voice Studio → Basic Models")
            }
            let audio16k = AudioResampler.resample(chunk, fromRate: sampleRate, toRate: 16000)

            let hubertOutput: OnnxRunOutput
            do {
                let hubertSession = try OnnxAudioSession(modelURL: hubertURL)
                guard let inputName = ["input_values", "input", "audio", "x", "wav", "input_waveform"].first(where: { hubertSession.inputNames.contains($0) }) ?? hubertSession.inputNames.first else {
                    return fail("у HuBERT нет входа для аудио (входы: \(hubertSession.inputNames.joined(separator: ", ")))")
                }
                hubertOutput = try hubertSession.run(inputs: [.f32(name: inputName, data: audio16k, shape: [1, audio16k.count])])
                // hubertSession is released when this scope exits, before the synthesizer loads.
            } catch {
                return fail("HuBERT: \(error.localizedDescription)")
            }
            guard hubertOutput.shape.count == 3, hubertOutput.shape[2] > 0 else {
                return fail("HuBERT вернул неожиданную форму \(hubertOutput.shape)")
            }
            let hubertFrames = hubertOutput.shape[1]
            let hubertDim = hubertOutput.shape[2]
            guard hubertFrames > 0, hubertOutput.samples.count == hubertFrames * hubertDim else {
                return fail("HuBERT вернул неполные признаки")
            }
            if featureDim > 0, hubertDim != featureDim {
                return fail("HuBERT размерность \(hubertDim) не совпадает с синтезаторной моделью (\(featureDim)) — нужен другой HuBERT (v1: 256, v2: 768)")
            }

            let rawF0 = F0Tracker.track(samples: audio16k, sampleRate: 16000)
            guard !rawF0.isEmpty else {
                return fail("не удалось определить высоту тона")
            }
            let pitch = RvcPitch.convert(f0: rawF0, transposeSemitones: request.pitchSemitones)
            guard let synthInputs = SynthesizerInputs(
                features: hubertOutput.samples,
                featureFrames: hubertFrames,
                featureDim: hubertDim,
                f0Hz: pitch.f0Hz,
                coarse: pitch.coarse,
                targetFrames: staticFrames,
                seed: UInt64.random(in: UInt64.min ... UInt64.max)
            ) else {
                return fail("несогласованные длины признаков и высоты тона")
            }

            func runSynthesizer(_ inputs: SynthesizerInputs) throws -> [Float] {
                let synthSession = try OnnxAudioSession(modelURL: request.modelURL)
                func inputName(_ candidates: [String], fallback: String) -> String {
                    return candidates.first(where: { synthSession.inputNames.contains($0) }) ?? fallback
                }
                let output = try synthSession.run(inputs: [
                    .f32(name: inputName(["phone"], fallback: "phone"), data: inputs.phone, shape: inputs.phoneShape),
                    .i64(name: inputName(["phone_lengths", "lengths"], fallback: "phone_lengths"), data: inputs.phoneLengths, shape: [1]),
                    .i64(name: inputName(["pitch"], fallback: "pitch"), data: inputs.pitch, shape: [1, inputs.frameCount]),
                    .f32(name: inputName(["pitchf", "f0_fine", "nsff0"], fallback: "pitchf"), data: inputs.pitchf, shape: [1, inputs.frameCount]),
                    .i64(name: inputName(["ds", "sid"], fallback: "ds"), data: inputs.speakerId, shape: [1]),
                    .f32(name: inputName(["rnd", "noise"], fallback: "rnd"), data: inputs.noise, shape: inputs.noiseShape)
                ])
                return output.samples
            }

            let produced: [Float]
            var usedInputs = synthInputs
            do {
                produced = try runSynthesizer(synthInputs)
            } catch {
                // Traced resizes inside the pitch encoder can bake the export
                // dummy length (100 frames in the standard RVC export) even
                // when every declared shape is dynamic. Retry once at that
                // length before giving up; the first error stays the reported one.
                if staticFrames == 0, synthInputs.frameCount != 100,
                   let retryInputs = SynthesizerInputs(
                       features: hubertOutput.samples,
                       featureFrames: hubertFrames,
                       featureDim: hubertDim,
                       f0Hz: pitch.f0Hz,
                       coarse: pitch.coarse,
                       targetFrames: 100,
                       seed: UInt64.random(in: UInt64.min ... UInt64.max)
                   ),
                   let retried = try? runSynthesizer(retryInputs) {
                    rvcOnnxLog.info("synthesizer refused T=\(synthInputs.frameCount, privacy: .public); T=100 retry succeeded")
                    usedInputs = retryInputs
                    produced = retried
                } else {
                    return fail("синтезатор (\(synthesizerShapesSummary), подано T=\(synthInputs.frameCount)): \(error.localizedDescription)")
                }
            }
            guard !produced.isEmpty, produced.allSatisfy({ $0.isFinite }) else {
                return fail("синтезатор вернул пустой или NaN результат")
            }
            // The graph emits at the model rate; recover it from the frame
            // count (100 fps pitch) so the output duration matches the chunk.
            let impliedRate = Double(produced.count) / (Double(usedInputs.frameCount) / 100.0)
            let resampled = AudioResampler.resample(produced, fromRate: impliedRate, toRate: sampleRate)
            if resampled.count == chunk.count {
                return resampled
            } else if resampled.count > chunk.count {
                return Array(resampled.prefix(chunk.count))
            } else {
                return resampled + [Float](repeating: 0, count: chunk.count - resampled.count)
            }
        }

        func convertSegmented(_ segmentLength: Int, _ overlapLength: Int) -> [Float]? {
            if input.count <= segmentLength {
                guard let converted = convertChunk(input, chunkStart: 0) else { return nil }
                return converted
            }

            var output = [Float](repeating: 0, count: input.count)
            var weights = [Float](repeating: 0, count: input.count)
            var start = 0
            while start < input.count {
                let end = min(start + segmentLength, input.count)
                let chunk = Array(input[start ..< end])
                guard let converted = convertChunk(chunk, chunkStart: start) else { return nil }
                let isFirst = start == 0
                let isLast = end == input.count
                for i in 0 ..< chunk.count {
                    var weight = 1.0
                    if !isFirst {
                        weight = min(weight, Double(i) / Double(overlapLength))
                    }
                    if !isLast {
                        weight = min(weight, Double(chunk.count - 1 - i) / Double(overlapLength))
                    }
                    output[start + i] += converted[i] * Float(weight)
                    weights[start + i] += Float(weight)
                }
                if isLast { break }
                start += segmentLength - overlapLength
            }

            for i in 0 ..< output.count {
                if weights[i] > 0.0001 {
                    output[i] /= weights[i]
                } else {
                    output[i] = input[i]
                }
            }
            return output
        }

        if let converted = convertSegmented(segment, overlap) {
            return self.sanitize(converted)
        }

        // A traced graph can refuse lengths away from its export dummy even
        // though its 1-second verification probe ran fine. Retry in
        // 1-second segments (the export verification length) before giving
        // up; the failure reason from the first attempt stays recorded if
        // this also fails.
        let retrySegment = max(1, Int(sampleRate))
        if retrySegment < segment,
           let converted = convertSegmented(retrySegment, min(retrySegment / 2, max(1, Int(sampleRate * 0.1)))) {
            rvcOnnxLog.info("full-length inference failed; 1-second segments succeeded")
            return self.sanitize(converted)
        }
        return nil
    }

    private static func sanitize(_ samples: [Float]) -> [Float] {
        return samples.map { sample in
            guard sample.isFinite else { return 0 }
            return min(max(sample, -0.999), 0.999)
        }
    }
}

/// A small autocorrelation pitch tracker used only when a graph declares an f0 input. It is
/// deliberately not RMVPE — that model is part of the exported graph in the intended pipeline —
/// but a graph that asks for f0 from outside needs *some* honest estimate, and silence must be
/// reported as 0 Hz rather than a guessed tone. Runs at 16 kHz with 10 ms frames.
private enum PitchTracker {
    static func track(samples: [Float], sampleRate: Double) -> [Float] {
        let decimation = max(1, Int((sampleRate / 16000.0).rounded()))
        let effectiveRate = sampleRate / Double(decimation)

        var downsampled: [Float] = []
        downsampled.reserveCapacity(samples.count / decimation)
        if decimation == 1 {
            downsampled = samples
        } else {
            var index = 0
            while index + decimation <= samples.count {
                var sum: Float = 0
                for offset in 0 ..< decimation {
                    sum += samples[index + offset]
                }
                downsampled.append(sum / Float(decimation))
                index += decimation
            }
        }

        let frameLength = 1024
        let hop = 160
        let minLag = max(2, Int(effectiveRate / 800.0))
        let maxLag = min(frameLength / 2, Int(effectiveRate / 50.0))
        guard downsampled.count >= frameLength, maxLag > minLag else {
            return []
        }

        var f0: [Float] = []
        var start = 0
        while start + frameLength <= downsampled.count {
            let frame = Array(downsampled[start ..< (start + frameLength)])
            var rms: Float = 0
            vDSP_rmsqv(frame, 1, &rms, vDSP_Length(frameLength))

            var estimate: Float = 0
            if rms > 0.01 {
                var energy: Float = 0
                vDSP_dotpr(frame, 1, frame, 1, &energy, vDSP_Length(frameLength))
                var scores = [Float](repeating: 0, count: maxLag + 2)
                var bestScore: Float = -1
                var bestLag = 0
                for lag in minLag ... maxLag {
                    var score: Float = 0
                    let count = frameLength - lag
                    frame.withUnsafeBufferPointer { buffer in
                        guard let base = buffer.baseAddress else { return }
                        vDSP_dotpr(base, 1, base + lag, 1, &score, vDSP_Length(count))
                    }
                    let normalized = score / Float(count)
                    scores[lag] = normalized
                    if normalized > bestScore {
                        bestScore = normalized
                        bestLag = lag
                    }
                }
                // First local peak near the global best (see F0Tracker):
                // periodic peaks repeat at lag multiples, and the global
                // maximum picking a multiple reads as an octave-down error.
                if bestLag > 0, bestScore > 0 {
                    for lag in minLag ... maxLag {
                        let previous = lag > 0 ? scores[lag - 1] : -Float.greatestFiniteMagnitude
                        let next = lag < maxLag ? scores[lag + 1] : -Float.greatestFiniteMagnitude
                        if scores[lag] >= previous, scores[lag] >= next, scores[lag] >= 0.9 * bestScore {
                            bestLag = lag
                            bestScore = scores[lag]
                            break
                        }
                    }
                }
                if bestLag > 0, energy > 0, bestScore > 0.25 * (energy / Float(frameLength)) {
                    estimate = Float(effectiveRate) / Float(bestLag)
                }
            }
            f0.append(estimate)
            start += hop
        }
        return f0
    }
}
