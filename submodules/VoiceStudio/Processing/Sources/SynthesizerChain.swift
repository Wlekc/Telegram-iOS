import Foundation

/// RVC pitch conversion, matching the reference implementation's mel scale:
/// f0 is transposed first, then mapped through
/// `1127 * log(1 + f0/700)` normalized between 50 Hz and 1100 Hz onto
/// 1...255 (unvoiced frames use pitch 1 and pitchf 0 Hz).
public enum RvcPitch {
    public static let f0Min: Float = 50
    public static let f0Max: Float = 1100

    private static var melMin: Float {
        return 1127 * log(1 + Self.f0Min / 700)
    }

    private static var melMax: Float {
        return 1127 * log(1 + Self.f0Max / 700)
    }

    public static func convert(f0: [Float], transposeSemitones: Float) -> (f0Hz: [Float], coarse: [Int64]) {
        let factor = powf(2.0, transposeSemitones / 12.0)
        let range = Self.melMax - Self.melMin
        var hz: [Float] = []
        hz.reserveCapacity(f0.count)
        var coarse: [Int64] = []
        coarse.reserveCapacity(f0.count)
        for value in f0 {
            guard value > 0 else {
                hz.append(0)
                coarse.append(1)
                continue
            }
            let transposed = value * factor
            hz.append(transposed)
            let mel = 1127 * log(1 + transposed / 700)
            let scaled = (1 + (mel - Self.melMin) * 254 / range).rounded()
            coarse.append(Int64(min(max(scaled, 1), 255)))
        }
        return (hz, coarse)
    }
}

/// The six tensors a synthesizer-only RVC graph consumes, built from HuBERT
/// features (50 fps) and a 100 fps pitch track. Pure value construction —
/// no inference here, so every shape contract is host-testable.
public struct SynthesizerInputs {
    public let phone: [Float]
    public let phoneShape: [Int]
    public let phoneLengths: [Int64]
    public let pitch: [Int64]
    public let pitchf: [Float]
    public let speakerId: [Int64]
    public let noise: [Float]
    public let noiseShape: [Int]
    public let frameCount: Int

    /// - Parameters:
    ///   - features: flat row-major `[featureFrames, featureDim]` HuBERT output.
    ///   - f0Hz/coarse: per-frame pitch at 100 fps (already transposed).
    ///   - targetFrames: graph window length; 0 keeps the pitch length.
    ///   - offset: start in the shared 100 fps timeline, including odd starts.
    ///   - seed: noise RNG seed (deterministic for tests; production passes a fresh one).
    /// - Returns: nil when the inputs are inconsistent (empty, wrong flat size,
    ///   or pitch/f0 frame counts disagree).
    public init?(features: [Float], featureFrames: Int, featureDim: Int, f0Hz: [Float], coarse: [Int64], targetFrames: Int = 0, offset: Int = 0, seed: UInt64) {
        guard featureFrames > 0, featureDim > 0, f0Hz.indices.contains(offset),
              coarse.count == f0Hz.count,
              featureFrames <= features.count / featureDim, features.count == featureFrames * featureDim else {
            return nil
        }
        let frames = targetFrames > 0 ? targetFrames : f0Hz.count
        guard (1...3000).contains(frames) else { return nil }
        let valid = min(frames, f0Hz.count - offset)
        var phone = [Float](repeating: 0, count: frames * featureDim)
        for i in 0 ..< valid {
            // HuBERT may omit the final partial receptive field.
            let source = min((offset + i) / 2, featureFrames - 1) * featureDim
            for channel in 0 ..< featureDim {
                phone[i * featureDim + channel] = features[source + channel]
            }
        }
        self.frameCount = frames
        self.phone = phone
        self.phoneShape = [1, frames, featureDim]
        self.phoneLengths = [Int64(frames)]
        let range = offset ..< (offset + valid)
        self.pitch = Array(coarse[range]) + [Int64](repeating: 1, count: frames - valid)
        self.pitchf = Array(f0Hz[range]) + [Float](repeating: 0, count: frames - valid)
        self.speakerId = [0]
        self.noiseShape = [1, 192, frames]
        self.noise = Self.gaussianNoise(count: 192 * frames, seed: seed)
    }

    /// Render on the destination sample clock. Never publish a partial result.
    public static func render(totalFrames: Int, window: Int, samplesPerFrame: Int, run: (Int) throws -> [Float]?) rethrows -> [Float]? {
        guard (1...3000).contains(totalFrames), (1...3000).contains(window), (1...480).contains(samplesPerFrame) else { return nil }
        let overlap = min(10, window / 2)
        var output = [Float](repeating: 0, count: totalFrames * samplesPerFrame)
        var offset = 0
        while offset < totalFrames {
            guard let audio = try run(offset), audio.count == window * samplesPerFrame,
                  audio.allSatisfy({ $0.isFinite }) else { return nil }
            let start = offset * samplesPerFrame
            let fade = offset == 0 ? 0 : overlap * samplesPerFrame
            for i in 0 ..< min(audio.count, output.count - start) {
                if i < fade {
                    let mix = Float(i + 1) / Float(fade + 1)
                    output[start + i] = output[start + i] * (1 - mix) + audio[i] * mix
                } else {
                    output[start + i] = audio[i]
                }
            }
            if offset + window >= totalFrames { break }
            offset += window - overlap
        }
        return output
    }

    /// Standard-normal samples via Box–Muller over a seeded SplitMix64.
    public static func gaussianNoise(count: Int, seed: UInt64) -> [Float] {
        guard count > 0 else {
            return []
        }
        var state = seed
        func nextUnit() -> Double {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            z = z ^ (z >> 31)
            return Double(z >> 11) / Double(1 << 53)
        }
        var output = [Float]()
        output.reserveCapacity(count)
        while output.count < count {
            let u1 = max(nextUnit(), 1e-12)
            let u2 = nextUnit()
            let radius = sqrt(-2.0 * log(u1))
            let angle = 2.0 * Double.pi * u2
            output.append(Float(radius * cos(angle)))
            if output.count < count {
                output.append(Float(radius * sin(angle)))
            }
        }
        return output
    }
}
