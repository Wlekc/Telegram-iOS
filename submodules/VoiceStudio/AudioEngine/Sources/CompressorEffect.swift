import Foundation
import Accelerate

/// Downward compressor with a soft knee and an envelope follower.
///
/// Its job on speech is to stop the quiet syllables disappearing under the loud ones without the
/// pumping that a hard knee gives, so the default ratio is gentle (3:1) and the knee is wide.
/// Look-ahead is optional: with it the compressor can duck *before* a transient arrives, which is
/// what makes it transparent, but it adds latency and therefore is off in REAL-TIME mode.
public final class CompressorEffect: AudioEffect, LatencyReportingEffect {
    public let identifier = "compressor"
    public let displayName = "Compressor"

    private let queue = DispatchQueue(label: "VoiceStudio.CompressorEffect")

    private var thresholdDB: Float = -18
    private var ratio: Float = 3
    private var attackMS: Float = 10
    private var releaseMS: Float = 120
    private var kneeDB: Float = 6
    private var makeupDB: Float = 0
    private var lookaheadMS: Float = 0

    private var envelopeDB: Float = -120
    /// Look-ahead delay line. Empty when look-ahead is off.
    private var delayLine: [Float] = []
    private var delayIndex: Int = 0
    private var pendingGain: Float = 1

    public init() {}

    public var parameters: [AudioEffectParameter] {
        return [
            AudioEffectParameter(identifier: "threshold", displayName: "Threshold", range: -60 ... 0, value: self.thresholdDB, unit: "dB"),
            AudioEffectParameter(identifier: "ratio", displayName: "Ratio", range: 1 ... 12, value: self.ratio, unit: ":1"),
            AudioEffectParameter(identifier: "attack", displayName: "Attack", range: 0.1 ... 100, value: self.attackMS, unit: "ms"),
            AudioEffectParameter(identifier: "release", displayName: "Release", range: 5 ... 1000, value: self.releaseMS, unit: "ms"),
            AudioEffectParameter(identifier: "knee", displayName: "Knee", range: 0 ... 24, value: self.kneeDB, unit: "dB"),
            AudioEffectParameter(identifier: "makeup", displayName: "Makeup gain", range: 0 ... 18, value: self.makeupDB, unit: "dB"),
            AudioEffectParameter(identifier: "lookahead", displayName: "Look-ahead", range: 0 ... 10, value: self.lookaheadMS, unit: "ms"),
        ]
    }

    public func setParameter(identifier: String, value: Float) {
        self.queue.sync {
            switch identifier {
            case "threshold": self.thresholdDB = value
            case "ratio": self.ratio = max(1, value)
            case "attack": self.attackMS = max(0.1, value)
            case "release": self.releaseMS = max(1, value)
            case "knee": self.kneeDB = max(0, value)
            case "makeup": self.makeupDB = value
            case "lookahead": self.lookaheadMS = max(0, value)
            default: break
            }
        }
    }

    public func reset() {
        self.queue.sync {
            self.envelopeDB = -120
            self.delayLine.removeAll(keepingCapacity: false)
            self.delayIndex = 0
            self.pendingGain = 1
        }
    }

    public var supportsRealtime: Bool {
        // Look-ahead needs the whole window buffered, which is a fixed delay the caller must
        // compensate for; the REAL-TIME mode does not take that on.
        return self.queue.sync { self.lookaheadMS <= 0 }
    }

    public func latencySamples(sampleRate: Double) -> Int {
        return self.queue.sync { Int(self.lookaheadMS * Float(sampleRate) / 1000.0) }
    }

    /// Static gain reduction for a signal at `levelDB` — the curve, computed without audio. Tests
    /// use it to pin the threshold/ratio/knee behaviour; the running compressor follows it.
    public func gainReductionDB(forLevel levelDB: Float) -> Float {
        let threshold = self.thresholdDB
        let knee = max(self.kneeDB, 0.001)
        let ratio = max(self.ratio, 1)

        if levelDB < threshold - knee * 0.5 {
            return 0
        }
        if levelDB > threshold + knee * 0.5 {
            // Over threshold: slope is (1/ratio - 1), so the output rises slower than the input.
            return (1.0 / ratio - 1.0) * (levelDB - threshold)
        }
        // Soft-knee quadratic interpolation across the knee so there is no kink at the threshold.
        let x = levelDB - threshold + knee * 0.5
        let slope = (1.0 / ratio - 1.0) / (2.0 * knee)
        return slope * x * x
    }

    public func process(_ samples: inout [Float], sampleRate: Double) {
        guard !samples.isEmpty else { return }
        self.queue.sync {
            self.lastRate = sampleRate
            let lookaheadSamples = Int(self.lookaheadMS * Float(sampleRate) / 1000.0)
            if lookaheadSamples > 0 {
                if self.delayLine.count != lookaheadSamples {
                    self.delayLine = [Float](repeating: 0, count: lookaheadSamples)
                    self.delayIndex = 0
                }
            } else if !self.delayLine.isEmpty {
                self.delayLine.removeAll(keepingCapacity: true)
                self.delayIndex = 0
            }

            // Envelope coefficients: a one-pole reaching ~63% of the target in one time constant.
            let attackCoef = Self.onePoleCoefficient(timeMS: self.attackMS, sampleRate: sampleRate)
            let releaseCoef = Self.onePoleCoefficient(timeMS: self.releaseMS, sampleRate: sampleRate)
            let makeup = pow(10.0, self.makeupDB / 20.0)

            let threshold = self.thresholdDB
            let knee = max(self.kneeDB, 0.001)
            let ratio = max(self.ratio, 1)

            var envelope = self.envelopeDB

            for i in 0 ..< samples.count {
                let input = samples[i]

                // Detector: peak of |x| in dB, which tracks speech transients without the
                // full-wave-rectifier buzzing a RMS detector gives on short buffers.
                let magnitude = abs(input)
                let levelDB = magnitude > 1e-9 ? 20 * log10(magnitude) : -120

                // Envelope follower: attack when the level rises, release when it falls.
                let coef = levelDB > envelope ? attackCoef : releaseCoef
                envelope = coef * envelope + (1 - coef) * levelDB

                // Static curve for the followed level.
                var reduction: Float = 0
                if envelope >= threshold - knee * 0.5 {
                    if envelope > threshold + knee * 0.5 {
                        reduction = (1.0 / ratio - 1.0) * (envelope - threshold)
                    } else {
                        let x = envelope - threshold + knee * 0.5
                        let slope = (1.0 / ratio - 1.0) / (2.0 * knee)
                        reduction = slope * x * x
                    }
                }
                let targetGain = pow(10.0, reduction / 20.0) * makeup

                if lookaheadSamples > 0 {
                    // Write the *next* output through the delayed input, so the gain has already
                    // been computed from the sample that is about to leave the delay line.
                    let delayed = self.delayLine[self.delayIndex]
                    self.delayLine[self.delayIndex] = input
                    self.delayIndex = (self.delayIndex + 1) % lookaheadSamples
                    // Smooth the gain itself rather than the level: that is what removes the
                    // zipper noise on rapidly changing gain.
                    self.pendingGain = self.smoothGain(from: self.pendingGain, to: targetGain)
                    samples[i] = delayed * self.pendingGain
                } else {
                    self.pendingGain = targetGain
                    samples[i] = input * targetGain
                }
            }

            self.envelopeDB = envelope
        }
    }

    private func smoothGain(from current: Float, to target: Float) -> Float {
        // Asymmetric: snap up fast (so transients are caught), fall back slowly (so the release is
        // inaudible). Roughly the same time constants as the detector, applied to gain.
        let rising = target > current
        let coef = Self.onePoleCoefficient(timeMS: rising ? self.attackMS : self.releaseMS, sampleRate: self.lastRate)
        return coef * current + (1 - coef) * target
    }

    private var lastRate: Double = 44100

    private static func onePoleCoefficient(timeMS: Float, sampleRate: Double) -> Float {
        let seconds = max(Double(timeMS), 0.01) / 1000.0
        let samples = seconds * sampleRate
        // exp(-1) per time constant: reaches 63% after `samples` frames.
        return Float(exp(-1.0 / max(samples, 1.0)))
    }
}
