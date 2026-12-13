import Foundation
import Accelerate

/// Linear-interpolation resampler for the offline conversion chain. Deliberately
/// simple: inputs are speech-band signals, segment joins are crossfaded by the
/// caller, and the final encode is lossy anyway. Length is preserved in
/// duration (outCount = round(inCount * toRate / fromRate)).
public enum AudioResampler {
    public static func resample(_ input: [Float], fromRate: Double, toRate: Double) -> [Float] {
        guard !input.isEmpty, fromRate > 0, toRate > 0 else {
            return input
        }
        if abs(fromRate - toRate) < 0.5 {
            return input
        }
        let outputCount = max(1, Int((Double(input.count) * toRate / fromRate).rounded()))
        var output = [Float](repeating: 0, count: outputCount)
        let step = fromRate / toRate
        for i in 0 ..< outputCount {
            let position = Double(i) * step
            let lower = min(Int(position), input.count - 1)
            let upper = min(lower + 1, input.count - 1)
            let fraction = Float(position - Double(lower))
            output[i] = input[lower] + (input[upper] - input[lower]) * fraction
        }
        return output
    }
}

/// Autocorrelation pitch tracker for the synthesizer chain (stage 1; RMVPE
/// replaces it later). 10 ms hop, frames at the input rate (16 kHz in the
/// chain), unvoiced/silent frames report 0 Hz. A median filter removes
/// isolated outliers and a neighbour-median snap repairs single-frame
/// octave jumps. Deterministic and host-testable on synthetic tones.
public enum F0Tracker {
    public static func track(samples: [Float], sampleRate: Double) -> [Float] {
        let hop = max(1, Int((sampleRate * 0.010).rounded()))
        let frameLength = max(256, Int((sampleRate * 0.064).rounded()))
        let minLag = max(2, Int(sampleRate / 1000.0))
        let maxLag = min(frameLength / 2, Int(sampleRate / 50.0))
        guard samples.count >= frameLength, maxLag > minLag else {
            return []
        }

        var raw: [Float] = []
        var start = 0
        while start + frameLength <= samples.count {
            let frame = Array(samples[start ..< (start + frameLength)])
            var rms: Float = 0
            vDSP_rmsqv(frame, 1, &rms, vDSP_Length(frameLength))

            var estimate: Float = 0
            if rms > 0.01 {
                var energy: Float = 0
                vDSP_dotpr(frame, 1, frame, 1, &energy, vDSP_Length(frameLength))
                var scores = [Float](repeating: 0, count: maxLag + 2)
                for lag in minLag ... maxLag {
                    var score: Float = 0
                    let count = frameLength - lag
                    frame.withUnsafeBufferPointer { buffer in
                        guard let base = buffer.baseAddress else { return }
                        vDSP_dotpr(base, 1, base + lag, 1, &score, vDSP_Length(count))
                    }
                    scores[lag] = score / Float(count)
                }
                // Periodic signals peak at every multiple of the period with
                // near-equal scores, so the global maximum often lands on a
                // multiple (octave-down errors). Take the first local peak
                // that reaches 90% of the global best instead.
                var bestScore: Float = -1
                var bestLag = 0
                for lag in minLag ... maxLag where scores[lag] > bestScore {
                    bestScore = scores[lag]
                    bestLag = lag
                }
                if bestLag > 0, bestScore > 0 {
                    var picked = 0
                    for lag in minLag ... maxLag {
                        let previous = lag > 0 ? scores[lag - 1] : -Float.greatestFiniteMagnitude
                        let next = lag < maxLag ? scores[lag + 1] : -Float.greatestFiniteMagnitude
                        if scores[lag] >= previous, scores[lag] >= next, scores[lag] >= 0.9 * bestScore {
                            picked = lag
                            break
                        }
                    }
                    if picked > 0 {
                        bestLag = picked
                        bestScore = scores[picked]
                    }
                }
                // Clarity gate: the best lag must explain a real share of the
                // frame energy, otherwise the frame is unvoiced.
                if bestLag > 0, energy > 0, bestScore > 0.3 * (energy / Float(frameLength)) {
                    var refinedLag = Double(bestLag)
                    if bestLag > minLag, bestLag < maxLag {
                        let alpha = Double(scores[bestLag - 1])
                        let beta = Double(scores[bestLag])
                        let gamma = Double(scores[bestLag + 1])
                        let denominator = alpha - 2.0 * beta + gamma
                        if abs(denominator) > 1e-12 {
                            let shift = 0.5 * (alpha - gamma) / denominator
                            if abs(shift) <= 1 {
                                refinedLag += shift
                            }
                        }
                    }
                    estimate = Float(sampleRate / refinedLag)
                }
            }
            raw.append(estimate)
            start += hop
        }
        return self.smooth(raw)
    }

    private static func smooth(_ f0: [Float]) -> [Float] {
        guard f0.count >= 3 else {
            return f0
        }
        var output = f0
        // Median-of-5 smoothing (zeros are real values here: a majority of
        // unvoiced frames in the window keeps the frame unvoiced).
        for i in f0.indices {
            let window = (max(0, i - 2) ... min(f0.count - 1, i + 2)).map { f0[$0] }.sorted()
            output[i] = window[window.count / 2]
        }
        // Octave snap: a frame near double/half its voiced neighbours'
        // median is far more likely an autocorrelation octave error than
        // a real instant octave jump in speech.
        for i in output.indices where output[i] > 0 {
            var neighbours: [Float] = []
            for j in max(0, i - 3) ... min(output.count - 1, i + 3) where j != i && output[j] > 0 {
                neighbours.append(output[j])
            }
            guard neighbours.count >= 2 else {
                continue
            }
            neighbours.sort()
            let reference = neighbours[neighbours.count / 2]
            guard reference > 0 else {
                continue
            }
            let ratio = output[i] / reference
            if (ratio > 1.9 && ratio < 2.1) || (ratio > 0.47 && ratio < 0.53) {
                output[i] = reference
            }
        }
        return output
    }
}
