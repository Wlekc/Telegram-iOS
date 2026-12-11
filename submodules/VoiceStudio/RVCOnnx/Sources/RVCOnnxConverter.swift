import Foundation
import Accelerate
import VoiceStudioOnnxRuntime
import VoiceStudioProcessing

/// Runs a recording through an ONNX character-voice graph.
///
/// Two shapes of model are supported:
///
/// * **Converted `.pth` voices** (template generator graph + `weights.bin` beside it): the
///   three-stage RVC pipeline — HuBERT/ContentVec content features at 16 kHz, optional
///   retrieval-index blend, RMVPE pitch, then the generator at 32/40/48 kHz. This mirrors the
///   reference RVC inference order (protect/RMS-mix defaults included) so a voice converted
///   on-device sounds like the same checkpoint run through the PC pipeline.
/// * **Plain imported `.onnx` graphs** with a waveform input: one graph, whole waveform,
///   plus an f0 tensor when the graph declares one.
///
/// The safety shape is identical for both:
///
/// * sessions are created inside `convert` and destroyed before it returns — no model is
///   resident between recordings;
/// * long recordings are cut into segments with a crossfade, so joins do not click and one
///   inference never sees a whole long recording;
/// * a rough memory estimate refuses the conversion up front instead of jetsamming mid-flight;
/// * every failure returns nil, and the processor then sends the original bytes.
public enum RVCOnnxConverter {
    /// Longest stretch handed to a single-graph model in one inference, in seconds.
    public static let segmentSeconds: Double = 30
    /// Refuse when weights + samples estimate past this. The converted pipeline holds HuBERT
    /// (~378 MB) + RMVPE (~186 MB) + generator weights resident; iPhone 15 Pro Max has 8 GB,
    /// and this budget keeps the conversion comfortably inside it.
    public static let memoryBudgetBytes: Int64 = 2_500_000_000

    public static func convert(samples input: [Float], sampleRate: Double, request: CharacterModelRequest) -> [Float]? {
        guard !input.isEmpty else { return nil }
        guard FileManager.default.fileExists(atPath: request.modelURL.path) else { return nil }

        var estimatedBytes = Int64(input.count) * 4
        for url in [request.modelURL, request.hubertURL, request.rmvpeURL, request.indexURL].compactMap({ $0 }) {
            let fileSize = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64) ?? 0
            estimatedBytes += fileSize
        }
        // External generator weights (weights.bin beside model.onnx) count too.
        let weightsURL = request.modelURL.deletingLastPathComponent().appendingPathComponent("weights.bin")
        if let size = (try? FileManager.default.attributesOfItem(atPath: weightsURL.path)[.size] as? Int64) ?? nil {
            estimatedBytes += size
        }
        guard estimatedBytes < self.memoryBudgetBytes else { return nil }

        if request.hubertURL != nil, request.rmvpeURL != nil {
            return self.convertPipeline(samples: input, sampleRate: sampleRate, request: request)
        }
        return self.convertSingleGraph(samples: input, sampleRate: sampleRate, request: request)
    }

    // MARK: - Three-stage pipeline (converted .pth voices)

    private static func convertPipeline(samples input: [Float], sampleRate: Double, request: CharacterModelRequest) -> [Float]? {
        guard let hubertURL = request.hubertURL, let rmvpeURL = request.rmvpeURL else { return nil }
        let outSampleRate = request.modelSampleRate > 0 ? request.modelSampleRate : 48000

        var hubert: OnnxAudioSession?
        var rmvpe: OnnxAudioSession?
        var generator: OnnxAudioSession?
        defer {
            hubert = nil
            rmvpe = nil
            generator = nil
        }
        do {
            hubert = try OnnxAudioSession(modelURL: hubertURL)
            rmvpe = try OnnxAudioSession(modelURL: rmvpeURL)
            generator = try OnnxAudioSession(modelURL: request.modelURL)
        } catch {
            return nil
        }
        guard let hubert = hubert, let rmvpe = rmvpe, let generator = generator else { return nil }

        let index: FaissIndex? = request.indexURL.flatMap { try? FaissIndex.load(url: $0) }

        let x16 = Resampler.resample(input, from: Int(sampleRate), to: 16000)
        guard x16.count >= 3200 else { return nil }

        let win = 96000
        let ov = 16000
        let chunks = self.plan(total: x16.count, window: win, overlap: ov)
        let outOverlap = ov * outSampleRate / 16000
        var output = [Float](repeating: 0, count: x16.count * outSampleRate / 16000)
        var weights = [Float](repeating: 0, count: output.count)

        for (indexPos, range) in chunks.enumerated() {
            let length = range.count
            var chunk = [Float](repeating: 0, count: ((length + 319) / 320) * 320)
            chunk.replaceSubrange(0 ..< length, with: x16[range])
            guard let converted = self.convertChunk(chunk16k: chunk, hubert: hubert, rmvpe: rmvpe, generator: generator, index: index, request: request, outSampleRate: outSampleRate) else {
                return nil
            }
            let valid = length * outSampleRate / 16000
            let startOut = range.lowerBound * outSampleRate / 16000
            let isFirst = indexPos == 0
            let isLast = indexPos == chunks.count - 1
            for i in 0 ..< min(valid, converted.count) {
                var weight = 1.0
                if !isFirst {
                    weight = min(weight, Double(i) / Double(max(outOverlap, 1)))
                }
                if !isLast {
                    weight = min(weight, Double(valid - 1 - i) / Double(max(outOverlap, 1)))
                }
                let target = startOut + i
                if target >= 0 && target < output.count {
                    output[target] += converted[i] * Float(weight)
                    weights[target] += Float(weight)
                }
            }
        }

        for i in output.indices {
            if weights[i] > 0.0001 {
                output[i] /= weights[i]
            }
        }
        let restored = Resampler.resample(output, from: outSampleRate, to: Int(sampleRate))
        return self.sanitize(restored)
    }

    private static func convertChunk(chunk16k: [Float], hubert: OnnxAudioSession, rmvpe: OnnxAudioSession, generator: OnnxAudioSession, index: FaissIndex?, request: CharacterModelRequest, outSampleRate: Int) -> [Float]? {
        let frames = chunk16k.count / 160
        guard frames > 0 else { return nil }

        // Content features: HuBERT over reflect-padded audio so frame count matches n/320.
        let padded = self.reflectPad(chunk16k, pad: 160)
        var feats: [Float]
        let featureFrames: Int
        do {
            let inputName = hubert.inputNames.first ?? "input"
            let shape: [Int] = (hubert.inputShapes.first?.count ?? 2) >= 3 ? [1, 1, padded.count] : [1, padded.count]
            let output = try hubert.run(inputs: [.f32(name: inputName, data: padded, shape: shape)])
            if output.shape.count == 3 && output.shape[2] == 768 {
                feats = output.samples
                featureFrames = output.shape[1]
            } else if output.shape.count == 3 && output.shape[1] == 768 {
                let count = output.shape[2]
                var transposed = [Float](repeating: 0, count: output.samples.count)
                for frame in 0 ..< count {
                    for channel in 0 ..< 768 {
                        transposed[frame * 768 + channel] = output.samples[channel * count + frame]
                    }
                }
                feats = transposed
                featureFrames = count
            } else {
                return nil
            }
        } catch {
            return nil
        }
        guard featureFrames > 0, feats.count >= featureFrames * 768 else { return nil }

        // Pitch: RMVPE salience -> Hz per 10 ms frame, transposed by the profile setting.
        var pitchHz: [Float]
        do {
            let inputName = rmvpe.inputNames.first ?? "input"
            let shape: [Int] = (rmvpe.inputShapes.first?.count ?? 2) >= 3 ? [1, 1, chunk16k.count] : [1, chunk16k.count]
            let output = try rmvpe.run(inputs: [.f32(name: inputName, data: chunk16k, shape: shape)])
            if output.shape.last == 360 {
                pitchHz = self.decodeSalience(output.samples, threshold: 0.03) { bin in
                    1997.3794084376191 + 20.0 * Double(bin)
                }
            } else {
                pitchHz = output.samples
            }
        } catch {
            return nil
        }
        if pitchHz.count != frames {
            pitchHz = pitchHz.count > frames ? Array(pitchHz.prefix(frames)) : pitchHz + [Float](repeating: 0, count: frames - pitchHz.count)
        }
        let transpose = powf(2.0, request.pitchSemitones / 12.0)
        for i in pitchHz.indices where pitchHz[i] > 0 {
            pitchHz[i] *= transpose
        }

        let protect: Float = 0.33
        let originalFeats = Array(feats)
        if let index = index, request.indexRate > 0 {
            index.blend(feats: &feats, frames: featureFrames, rate: request.indexRate)
        }

        let pLen = min(featureFrames * 2, frames)
        guard pLen > 0 else { return nil }
        var phone = [Float](repeating: 0, count: pLen * 768)
        for t in 0 ..< pLen {
            let sourceFrame = min(t / 2, featureFrames - 1)
            let voiced = t < pitchHz.count && pitchHz[t] > 0
            let target = t * 768
            let source = sourceFrame * 768
            if !voiced {
                for c in 0 ..< 768 {
                    phone[target + c] = feats[source + c] * protect + originalFeats[source + c] * (1 - protect)
                }
            } else {
                for c in 0 ..< 768 {
                    phone[target + c] = feats[source + c]
                }
            }
        }

        let melMin = 1127.0 * log(1 + 50.0 / 700.0)
        let melMax = 1127.0 * log(1 + 1100.0 / 700.0)
        func coarse(_ frequency: Float) -> Int64 {
            var mel = 1127.0 * log(1 + Double(frequency) / 700.0)
            if mel > 0 {
                mel = (mel - melMin) * 254.0 / (melMax - melMin) + 1.0
            }
            return Int64(min(255.0, max(1.0, mel.rounded())))
        }
        let pitchCoarse = (0 ..< pLen).map { coarse(tPitchHz(pitchHz, $0)) }
        let pitchFine = (0 ..< pLen).map { tPitchHz(pitchHz, $0) }
        let noise = self.gaussianNoise(count: 192 * pLen, scale: 0.667)

        let audio: [Float]
        do {
            let output = try generator.run(inputs: [
                .f32(name: "phone", data: phone, shape: [1, pLen, 768]),
                .i64(name: "phone_lengths", data: [Int64(pLen)], shape: [1]),
                .i64(name: "pitch", data: pitchCoarse, shape: [1, pLen]),
                .f32(name: "pitchf", data: pitchFine, shape: [1, pLen]),
                .i64(name: "ds", data: [0], shape: [1]),
                .f32(name: "rnd", data: noise, shape: [1, 192, pLen]),
            ])
            audio = output.samples
        } catch {
            return nil
        }

        let want = chunk16k.count * outSampleRate / 16000
        var trimmed = audio
        if trimmed.count > want {
            trimmed = Array(trimmed.prefix(want))
        } else if trimmed.count < want {
            trimmed += [Float](repeating: 0, count: want - trimmed.count)
        }
        self.rmsMix(input16k: chunk16k, output: &trimmed, outputSampleRate: outSampleRate, rate: 0.25)
        return trimmed
    }

    private static func tPitchHz(_ pitchHz: [Float], _ index: Int) -> Float {
        return index < pitchHz.count ? pitchHz[index] : 0
    }

    /// Salience [T, 360] -> F0 Hz: per frame, the weighted centroid of the 9 bins around the
    /// maximum (RVC/torchfcpe decoding), silenced below the threshold.
    private static func decodeSalience(_ salience: [Float], threshold: Float, cents: (Int) -> Double) -> [Float] {
        let bins = 360
        let frameCount = salience.count / bins
        var result = [Float](repeating: 0, count: frameCount)
        for frame in 0 ..< frameCount {
            let base = frame * bins
            var bestIndex = 0
            var bestValue = -Float.greatestFiniteMagnitude
            for i in 0 ..< bins {
                let value = salience[base + i]
                if value > bestValue {
                    bestValue = value
                    bestIndex = i
                }
            }
            guard bestValue > threshold else { continue }
            var numerator = 0.0
            var denominator = 0.0
            for i in max(0, bestIndex - 4) ..< min(bins, bestIndex + 5) {
                let weight = Double(salience[base + i])
                numerator += weight * cents(i)
                denominator += weight
            }
            guard denominator > 0 else { continue }
            result[frame] = Float(10.0 * pow(2.0, (numerator / denominator) / 1200.0))
        }
        return result
    }

    private static func plan(total: Int, window: Int, overlap: Int) -> [Range<Int>] {
        var result: [Range<Int>] = []
        var start = 0
        while true {
            var end = min(start + window, total)
            if total - end < overlap + 320 {
                end = total
            }
            result.append(start ..< end)
            if end >= total {
                break
            }
            start = end - overlap
        }
        return result
    }

    private static func reflectPad(_ x: [Float], pad: Int) -> [Float] {
        guard !x.isEmpty, pad > 0 else { return x }
        var output = [Float](repeating: 0, count: x.count + 2 * pad)
        output.replaceSubrange(pad ..< (pad + x.count), with: x)
        for i in 0 ..< pad {
            output[pad - 1 - i] = x[min(i + 1, x.count - 1)]
            output[pad + x.count + i] = x[max(x.count - 2 - i, 0)]
        }
        return output
    }

    private static func rmsCurve(_ x: [Float], sampleRate: Int) -> [Float] {
        let hop = max(1, sampleRate / 2)
        let frame = hop * 2
        var cumulative = [Double](repeating: 0, count: x.count + 1)
        for i in x.indices {
            cumulative[i + 1] = cumulative[i] + Double(x[i]) * Double(x[i])
        }
        let n = 1 + x.count / hop
        return (0 ..< n).map { index in
            let center = index * hop
            let a = min(max(center - frame / 2, 0), x.count)
            let b = min(max(center + frame / 2, 0), x.count)
            return Float(sqrt((cumulative[b] - cumulative[a]) / Double(frame)))
        }
    }

    private static func rmsMix(input16k: [Float], output: inout [Float], outputSampleRate: Int, rate: Float) {
        guard rate < 0.999, !output.isEmpty else { return }
        let inCurve = self.rmsCurve(input16k, sampleRate: 16000)
        let outCurve = self.rmsCurve(output, sampleRate: outputSampleRate)
        func stretch(_ curve: [Float], _ index: Int) -> Double {
            guard curve.count > 1, output.count > 1 else { return Double(curve.first ?? 0) }
            let pos = Double(index) * Double(curve.count - 1) / Double(output.count - 1)
            let base = min(Int(pos), curve.count - 2)
            let fraction = pos - Double(base)
            return Double(curve[base]) * (1 - fraction) + Double(curve[base + 1]) * fraction
        }
        for i in output.indices {
            let a = stretch(inCurve, i)
            let b = max(stretch(outCurve, i), 1e-6)
            output[i] = Float(Double(output[i]) * pow(a, Double(1 - rate)) * pow(b, Double(rate - 1)))
        }
    }

    private static func gaussianNoise(count: Int, scale: Float) -> [Float] {
        var result = [Float](repeating: 0, count: count)
        var i = 0
        while i < count {
            let u1 = Float(arc4random_uniform(1 << 24)) / Float(1 << 24)
            let u2 = Float(arc4random_uniform(1 << 24)) / Float(1 << 24)
            let radius = sqrt(max(-2.0 * log(max(u1, 1e-12)), 0.0))
            let angle = 2.0 * Float.pi * u2
            result[i] = radius * cos(angle) * scale
            if i + 1 < count {
                result[i + 1] = radius * sin(angle) * scale
            }
            i += 2
        }
        return result
    }

    // MARK: - Single-graph models (plain imported .onnx)

    private static func convertSingleGraph(samples input: [Float], sampleRate: Double, request: CharacterModelRequest) -> [Float]? {
        var session: OnnxAudioSession?
        do {
            session = try OnnxAudioSession(modelURL: request.modelURL)
        } catch {
            return nil
        }
        defer { session = nil }
        guard let session = session else { return nil }

        let needsF0 = session.inputNames.contains(where: { ["f0", "pitchf", "pitch", "f0_fine"].contains($0) })
        let f0Track: [Float]? = needsF0 ? PitchTracker.track(samples: input, sampleRate: sampleRate) : nil

        let segment = max(1, Int(sampleRate * self.segmentSeconds))
        let overlap = min(segment / 2, max(1, Int(sampleRate * 1.0)))

        func convertChunk(_ chunk: [Float], chunkStart: Int) -> [Float]? {
            var f0Slice: [Float]?
            if let f0Track = f0Track {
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
            guard let produced = try? session.run(samples: chunk, f0: f0Slice) else { return nil }
            if produced.count == chunk.count {
                return produced
            } else if produced.count > chunk.count {
                return Array(produced.prefix(chunk.count))
            } else {
                return produced + [Float](repeating: 0, count: chunk.count - produced.count)
            }
        }

        if input.count <= segment {
            guard let converted = convertChunk(input, chunkStart: 0) else { return nil }
            return self.sanitize(converted)
        }

        var output = [Float](repeating: 0, count: input.count)
        var weights = [Float](repeating: 0, count: input.count)
        var start = 0
        while start < input.count {
            let end = min(start + segment, input.count)
            let chunk = Array(input[start ..< end])
            guard let converted = convertChunk(chunk, chunkStart: start) else { return nil }
            let isFirst = start == 0
            let isLast = end == input.count
            for i in 0 ..< chunk.count {
                var weight = 1.0
                if !isFirst {
                    weight = min(weight, Double(i) / Double(overlap))
                }
                if !isLast {
                    weight = min(weight, Double(chunk.count - 1 - i) / Double(overlap))
                }
                output[start + i] += converted[i] * Float(weight)
                weights[start + i] += Float(weight)
            }
            if isLast { break }
            start += segment - overlap
        }

        for i in output.indices {
            if weights[i] > 0.0001 {
                output[i] /= weights[i]
            } else {
                output[i] = input[i]
            }
        }
        return self.sanitize(output)
    }

    private static func sanitize(_ samples: [Float]) -> [Float] {
        return samples.map { sample in
            guard sample.isFinite else { return 0 }
            return min(max(sample, -0.999), 0.999)
        }
    }
}

/// Sinc-table resampler (windowed, 16 zero crossings), the same shape as the reference
/// Android implementation: quality matters because both directions feed neural graphs.
public enum Resampler {
    public static func resample(_ x: [Float], from: Int, to: Int) -> [Float] {
        guard from != to, from > 0, to > 0, !x.isEmpty else {
            return x
        }
        let ratio = Double(to) / Double(from)
        let cutoff = min(1.0, ratio) * 0.97
        let zeros = 16.0
        let half = zeros / min(1.0, ratio)
        let res = 512.0
        let tableCount = Int(2 * half * res) + 2
        var tab = [Float](repeating: 0, count: tableCount)
        for i in 0 ..< tableCount {
            let u = Double(i) / res - half
            let a = Double.pi * cutoff * u
            let sinc = u == 0 ? 1.0 : sin(a) / a
            tab[i] = Float(cutoff * sinc * (0.5 + 0.5 * cos(Double.pi * u / half)))
        }
        let nOut = Int(floor(Double(x.count) * ratio))
        guard nOut > 0 else { return [] }
        var out = [Float](repeating: 0, count: nOut)
        for i in 0 ..< nOut {
            let t = Double(i) / ratio
            let j0 = Int(ceil(t - half))
            let j1 = Int(floor(t + half))
            var acc: Float = 0
            for j in max(j0, 0) ..< min(j1, x.count - 1) + 1 {
                let pos = (t - Double(j) + half) * res
                let k = Int(pos)
                let fraction = Float(pos - Double(k))
                if k >= 0 && k + 1 < tab.count {
                    acc += x[j] * (tab[k] * (1 - fraction) + tab[k + 1] * fraction)
                }
            }
            out[i] = acc
        }
        return out
    }
}

/// A small autocorrelation pitch tracker used only when a single-graph model declares an f0
/// input. It is deliberately not RMVPE — that model is part of the converted pipeline — but a
/// graph that asks for f0 from outside needs *some* honest estimate, and silence must be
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
                    if normalized > bestScore {
                        bestScore = normalized
                        bestLag = lag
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
