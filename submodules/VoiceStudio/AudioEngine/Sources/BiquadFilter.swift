import Foundation
import Accelerate

/// A direct-form-I biquad with RBJ Audio-EQ-Cookbook coefficients.
///
/// Every tone-shaping effect in Voice Studio (equalizer bands, high-pass for rumble, low-pass for
/// hiss, peaking cuts against sibilance) is one of these, so the coefficient maths lives in exactly
/// one place. Coefficients are recomputed only when a parameter changes, never per sample.
public struct BiquadCoefficients: Equatable {
    public var b0: Float = 1
    public var b1: Float = 0
    public var b2: Float = 0
    public var a1: Float = 0
    public var a2: Float = 0

    public init() {}

    /// Normalise so that a0 == 1, which is what the difference equation below assumes.
    public mutating func normalize(a0: Float) {
        guard a0 != 0, a0 != 1 else { return }
        self.b0 /= a0
        self.b1 /= a0
        self.b2 /= a0
        self.a1 /= a0
        self.a2 /= a0
    }
}

public enum BiquadKind: String, CaseIterable {
    case lowPass
    case highPass
    case bandPass
    case notch
    case peaking
    case lowShelf
    case highShelf
}

/// One biquad section. State is two delay elements, kept across chunks so a recording split into
/// blocks processes identically to one processed in a single call.
public final class BiquadFilter {
    public private(set) var coefficients = BiquadCoefficients()

    private var x1: Float = 0
    private var x2: Float = 0
    private var y1: Float = 0
    private var y2: Float = 0

    public init() {}

    public func reset() {
        self.x1 = 0
        self.x2 = 0
        self.y1 = 0
        self.y2 = 0
    }

    /// RBJ cookbook design.
    ///
    /// - Parameters:
    ///   - kind: the response shape.
    ///   - frequency: centre/corner frequency in Hz; clamped below Nyquist.
    ///   - sampleRate: Hz.
    ///   - q: quality factor. `nil` uses the classic default for the shape (0.707 for the
    ///         Butterworth-ish responses, 1.0 for peaking).
    ///   - gainDB: only meaningful for `peaking`, `lowShelf`, `highShelf`.
    public func design(_ kind: BiquadKind, frequency: Float, sampleRate: Double, q: Float? = nil, gainDB: Float = 0) {
        let nyquist = Float(sampleRate) * 0.5
        // Below ~1 Hz the coefficient maths loses precision; above Nyquist the response is
        // meaningless. Clamp rather than assert: this is driven by a UI slider.
        let f = min(max(frequency, 1.0), nyquist * 0.999)
        let w0 = 2.0 * Float.pi * f / Float(sampleRate)
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)

        let defaultQ: Float
        switch kind {
        case .lowPass, .highPass: defaultQ = 0.7071
        case .bandPass, .notch: defaultQ = 1.0
        case .peaking, .lowShelf, .highShelf: defaultQ = 1.0
        }
        let alpha = sinW0 / (2.0 * (q ?? defaultQ))

        let aAmp = pow(10.0, gainDB / 40.0)
        let aSqrt = aAmp.squareRoot()

        var b0: Float, b1: Float, b2: Float, a0: Float, a1: Float, a2: Float

        switch kind {
        case .lowPass:
            b0 = (1 - cosW0) / 2; b1 = 1 - cosW0; b2 = b0
            a0 = 1 + alpha; a1 = -2 * cosW0; a2 = 1 - alpha
        case .highPass:
            b0 = (1 + cosW0) / 2; b1 = -(1 + cosW0); b2 = b0
            a0 = 1 + alpha; a1 = -2 * cosW0; a2 = 1 - alpha
        case .bandPass:
            // Constant 0 dB peak gain.
            b0 = alpha; b1 = 0; b2 = -alpha
            a0 = 1 + alpha; a1 = -2 * cosW0; a2 = 1 - alpha
        case .notch:
            b0 = 1; b1 = -2 * cosW0; b2 = 1
            a0 = 1 + alpha; a1 = -2 * cosW0; a2 = 1 - alpha
        case .peaking:
            b0 = 1 + alpha * aAmp; b1 = -2 * cosW0; b2 = 1 - alpha * aAmp
            a0 = 1 + alpha / aAmp; a1 = -2 * cosW0; a2 = 1 - alpha / aAmp
        case .lowShelf:
            let twoSqrtAlphaAmp = 2 * aSqrt * alpha
            b0 = aAmp * ((aAmp + 1) - (aAmp - 1) * cosW0 + twoSqrtAlphaAmp)
            b1 = 2 * aAmp * ((aAmp - 1) - (aAmp + 1) * cosW0)
            b2 = aAmp * ((aAmp + 1) - (aAmp - 1) * cosW0 - twoSqrtAlphaAmp)
            a0 = (aAmp + 1) + (aAmp - 1) * cosW0 + twoSqrtAlphaAmp
            a1 = -2 * ((aAmp - 1) + (aAmp + 1) * cosW0)
            a2 = (aAmp + 1) + (aAmp - 1) * cosW0 - twoSqrtAlphaAmp
        case .highShelf:
            let twoSqrtAlphaAmp = 2 * aSqrt * alpha
            b0 = aAmp * ((aAmp + 1) + (aAmp - 1) * cosW0 + twoSqrtAlphaAmp)
            b1 = -2 * aAmp * ((aAmp - 1) + (aAmp + 1) * cosW0)
            b2 = aAmp * ((aAmp + 1) + (aAmp - 1) * cosW0 - twoSqrtAlphaAmp)
            a0 = (aAmp + 1) - (aAmp - 1) * cosW0 + twoSqrtAlphaAmp
            a1 = 2 * ((aAmp - 1) - (aAmp + 1) * cosW0)
            a2 = (aAmp + 1) - (aAmp - 1) * cosW0 - twoSqrtAlphaAmp
        }

        var c = BiquadCoefficients()
        c.b0 = b0; c.b1 = b1; c.b2 = b2; c.a1 = a1; c.a2 = a2
        c.normalize(a0: a0)
        self.coefficients = c
    }

    /// Process in place. Direct form I: fewer additions than II and no risk of the internal
    /// overflow that form II shows on very hot input.
    public func process(_ samples: inout [Float]) {
        guard !samples.isEmpty else { return }
        let c = self.coefficients
        let b0 = c.b0, b1 = c.b1, b2 = c.b2, a1 = c.a1, a2 = c.a2
        var x1 = self.x1, x2 = self.x2, y1 = self.y1, y2 = self.y2

        for i in 0 ..< samples.count {
            let x = samples[i]
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x
            y2 = y1; y1 = y
            samples[i] = y
        }

        self.x1 = x1; self.x2 = x2; self.y1 = y1; self.y2 = y2
    }

    /// Magnitude response in dB at `frequency` — used by the tests to pin the design maths without
    /// needing a real device, and by the UI to draw a band's curve.
    public func magnitudeDB(at frequency: Float, sampleRate: Double) -> Float {
        let w = 2.0 * Float.pi * frequency / Float(sampleRate)
        let cos1 = cos(w), cos2 = cos(2 * w)
        let sin1 = sin(w), sin2 = sin(2 * w)
        let c = self.coefficients

        let numRe = c.b0 + c.b1 * cos1 + c.b2 * cos2
        let numIm = -(c.b1 * sin1 + c.b2 * sin2)
        let denRe = 1 + c.a1 * cos1 + c.a2 * cos2
        let denIm = -(c.a1 * sin1 + c.a2 * sin2)

        let numMag = (numRe * numRe + numIm * numIm).squareRoot()
        let denMag = (denRe * denRe + denIm * denIm).squareRoot()
        guard denMag > 0 else { return -200 }
        return 20 * log10(numMag / denMag)
    }
}
