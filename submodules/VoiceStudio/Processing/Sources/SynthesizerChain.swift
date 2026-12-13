import Foundation

/// RVC pitch conversion, matching the reference implementation's mel scale:
/// f0 is transposed first, then mapped through
/// `1127 * log(1 + f0/700)` normalized between 50 Hz and 1100 Hz onto
/// 1...255 (0 is reserved for unvoiced frames).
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
                coarse.append(0)
                continue
            }
            let transposed = value * factor
            hz.append(transposed)
            let mel = 1127 * log(1 + transposed / 700)
            let scaled = ((mel - Self.melMin) * 255 / range).rounded()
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
    ///   - targetFrames: when the graph export baked a static time dimension,
    ///     inputs are padded with unvoiced zeros (or trimmed) to exactly this
    ///     many frames; 0 keeps the pitch length.
    ///   - seed: noise RNG seed (deterministic for tests; production passes a fresh one).
    /// - Returns: nil when the inputs are inconsistent (empty, wrong flat size,
    ///   or pitch/f0 frame counts disagree).
    public init?(features: [Float], featureFrames: Int, featureDim: Int, f0Hz: [Float], coarse: [Int64], targetFrames: Int = 0, seed: UInt64) {
        guard featureFrames > 0, featureDim > 0, !f0Hz.isEmpty,
              coarse.count == f0Hz.count,
              features.count == featureFrames * featureDim else {
            return nil
        }
        let frames = targetFrames > 0 ? targetFrames : f0Hz.count
        self.frameCount = frames
        self.phone = Self.resizeFeatures(features, fromFrames: featureFrames, toFrames: frames, dim: featureDim)
        self.phoneShape = [1, frames, featureDim]
        self.phoneLengths = [Int64(frames)]
        self.pitch = Self.adjust(coarse, toFrames: frames)
        self.pitchf = Self.adjust(f0Hz, toFrames: frames)
        self.speakerId = [0]
        self.noiseShape = [1, 192, frames]
        self.noise = Self.gaussianNoise(count: 192 * frames, seed: seed)
    }

    private static func adjust<T>(_ values: [T], toFrames: Int) -> [T] where T: ExpressibleByIntegerLiteral {
        if values.count == toFrames {
            return values
        } else if values.count > toFrames {
            return Array(values.prefix(toFrames))
        } else {
            var values = values
            values.append(contentsOf: [T](repeating: 0, count: toFrames - values.count))
            return values
        }
    }

    /// Nearest-neighbour time resize of flat `[fromFrames, dim]` features to
    /// `toFrames` frames — the same alignment RVC applies between its 50 fps
    /// content features and 100 fps pitch.
    public static func resizeFeatures(_ features: [Float], fromFrames: Int, toFrames: Int, dim: Int) -> [Float] {
        guard fromFrames > 0, toFrames > 0, dim > 0, features.count == fromFrames * dim else {
            return []
        }
        if fromFrames == toFrames {
            return features
        }
        var output = [Float](repeating: 0, count: toFrames * dim)
        for frame in 0 ..< toFrames {
            let source = min(fromFrames - 1, frame * fromFrames / toFrames)
            let sourceOffset = source * dim
            let targetOffset = frame * dim
            for channel in 0 ..< dim {
                output[targetOffset + channel] = features[sourceOffset + channel]
            }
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
