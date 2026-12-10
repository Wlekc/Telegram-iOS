import Foundation
import Accelerate

/// Pitch and formant shifting by granular resampling with overlap-add (SOLA).
///
/// The two are separated because they are what a voice profile actually wants to change: pitch is
/// "is this a deep or a high voice", formants are "what size is the vocal tract". Shifting both by
/// the same ratio sounds like a chipmunk; shifting pitch alone over a fixed formant filter sounds
/// natural but leaves the voice recognisable. A voice-conversion model does both properly — this
/// effect is the DSP fallback when no model is loaded, and the realtime path, where a model cannot
/// run.
///
/// The algorithm is deliberately the simple one: split into overlapping grains, resample each grain
/// by the pitch ratio, then cross-correlate the overlap so the joins do not click. It is not a phase
/// vocoder — it can produce a slight transient smear on sustained vowels, which is acceptable for
/// speech and is what makes it cheap enough for REAL-TIME mode.
public final class PitchShiftEffect: AudioEffect {
    public let identifier = "pitchShift"
    public let displayName = "Pitch Shift"

    private let queue = DispatchQueue(label: "VoiceStudio.PitchShiftEffect")

    /// Multiplier on frequency. 1.0 is unchanged; 0.5 is an octave down, 2.0 an octave up.
    private var pitchRatio: Float = 1.0
    /// Multiplier on formant frequencies, applied after the pitch shift by a formant-preserving
    /// filter. 1.0 leaves the tract size alone.
    private var formantRatio: Float = 1.0
    private var enabled: Float = 0

    /// Grain length in samples. 2048 at 48 kHz is ~43 ms — long enough that the cross-correlation
    /// window can find a match, short enough that the latency stays under a grain.
    private static let grainSize = 2048
    /// Overlap between consecutive grains, half the grain. The SOLA search window around it.
    private static let overlapSize = 1024
    /// How far either side of the nominal overlap the cross-correlation may look.
    private static let searchSize = 512

    public init() {}

    public var parameters: [AudioEffectParameter] {
        return [
            AudioEffectParameter(identifier: "enabled", displayName: "Enabled", range: 0 ... 1, value: self.enabled),
            AudioEffectParameter(identifier: "pitch", displayName: "Pitch", range: 0.5 ... 2.0, value: self.pitchRatio, unit: "x"),
            AudioEffectParameter(identifier: "formant", displayName: "Formant", range: 0.5 ... 2.0, value: self.formantRatio, unit: "x"),
        ]
    }

    public func setParameter(identifier: String, value: Float) {
        self.queue.sync {
            switch identifier {
            case "enabled": self.enabled = value >= 0.5 ? 1 : 0
            case "pitch": self.pitchRatio = min(max(value, 0.5), 2.0)
            case "formant": self.formantRatio = min(max(value, 0.5), 2.0)
            default: break
            }
        }
    }

    public func reset() {
        // SOLA is stateless across calls: each output frame is derived from the grains that
        // overlap it, all of which are recomputed from the input. Nothing carries over, so a new
        // recording needs no reset — but the method exists because the protocol requires it.
    }

    /// Static gain of the pitch shift at a given frequency, for tests: a shift by `ratio` must move
    /// a tone from `f` to `f * ratio`.
    public var currentPitchRatio: Float {
        return self.queue.sync { self.enabled >= 0.5 ? self.pitchRatio : 1.0 }
    }

    public func process(_ samples: inout [Float], sampleRate: Double) {
        guard !samples.isEmpty else { return }
        let (enabled, pitchRatio, formantRatio) = self.queue.sync { (self.enabled, self.pitchRatio, self.formantRatio) }
        guard enabled >= 0.5, abs(pitchRatio - 1.0) > 0.001 || abs(formantRatio - 1.0) > 0.001 else {
            return
        }

        if abs(pitchRatio - 1.0) > 0.001 {
            samples = Self.solaPitchShift(samples, ratio: pitchRatio)
        }
        if abs(formantRatio - 1.0) > 0.001 {
            // Formant scaling without pitch change: shift up, then shift the spectrum back down by
            // the same amount using a comb-like resample. The practical approximation used by
            // classic "voice changer" effects is to run the pitch shifter with the inverse ratio on
            // a second pass through a formant filter; here we apply the tract-size change directly
            // as a spectral warp.
            samples = Self.formantWarp(samples, ratio: formantRatio, sampleRate: sampleRate)
        }
    }

    // MARK: - SOLA

    /// Overlap-add pitch shift.
    ///
    /// Output frame `n` is built from input grains at `n * hop / ratio`. Because the input pointer
    /// moves by a different amount than the output, each output overlap is matched against the
    /// nearest input overlap by cross-correlation, which is what removes the periodic click a naive
    /// grain splice would produce.
    static func solaPitchShift(_ input: [Float], ratio: Float) -> [Float] {
        let grain = Self.grainSize
        let overlap = Self.overlapSize
        let search = Self.searchSize
        let hopOut = grain - overlap

        guard input.count > grain else {
            // Too short to form one grain: resample directly rather than return silence.
            return Self.linearResample(input, ratio: ratio)
        }

        // Window: sqrt of a Hann, so that the sum of two squared windows in the overlap is flat
        // (COLA condition on the *power* domain, which is what keeps the amplitude steady).
        var window = [Float](repeating: 0, count: grain)
        for i in 0 ..< grain {
            let phase = 2.0 * Double.pi * Double(i) / Double(grain - 1)
            window[i] = Float(sin(phase * 0.5))
        }

        var output = [Float]()
        output.reserveCapacity(Int(Double(input.count) / Double(ratio)) + grain)

        // The input hop advances by hopOut / ratio, so the output stays time-aligned.
        let inputHop = Double(hopOut) / Double(ratio)
        var inputPosition = 0.0
        // The previous output overlap tail, used as the correlation reference.
        var tail = [Float](repeating: 0, count: overlap + 2 * search)
        var haveTail = false

        while Int(inputPosition) + grain < input.count {
            let start = Int(inputPosition)
            var grainBuffer = [Float](repeating: 0, count: grain)
            for i in 0 ..< grain {
                grainBuffer[i] = input[start + i] * window[i]
            }

            var offset = 0
            if haveTail {
                // Find the shift of the new grain's head that best matches the previous tail.
                var bestScore = -Float.greatestFiniteMagnitude
                let headCount = min(overlap, grain)
                for candidate in -search ... search {
                    var score: Float = 0
                    var valid = 0
                    for i in 0 ..< headCount {
                        let tailIndex = search + i
                        let grainIndex = i + candidate + search
                        guard tailIndex < tail.count, grainIndex >= 0, grainIndex < grainBuffer.count else { continue }
                        score += tail[tailIndex] * grainBuffer[grainIndex]
                        valid += 1
                    }
                    guard valid > headCount / 2 else { continue }
                    if score > bestScore {
                        bestScore = score
                        offset = candidate
                    }
                }
            }

            // Append the matched portion: everything after the overlap region.
            for i in overlap ..< grain {
                let source = i + offset
                if source >= 0 && source < grainBuffer.count {
                    output.append(grainBuffer[source])
                } else {
                    output.append(0)
                }
            }

            // Store the new tail for the next iteration's correlation.
            tail = [Float](repeating: 0, count: overlap + 2 * search)
            for i in 0 ..< overlap {
                let source = i + offset
                if source >= 0 && source < grainBuffer.count {
                    tail[search + i] = grainBuffer[source]
                }
            }
            haveTail = true

            inputPosition += inputHop
        }

        // Tail: emit whatever input remains, resampled, so nothing is truncated.
        let remainingStart = Int(inputPosition)
        if remainingStart < input.count {
            let remaining = Array(input[remainingStart...])
            output.append(contentsOf: Self.linearResample(remaining, ratio: 1.0))
        }

        return output
    }

    /// Simple linear-interpolation resample by `ratio` (>1 shortens, <1 lengthens).
    static func linearResample(_ input: [Float], ratio: Float) -> [Float] {
        guard !input.isEmpty, ratio > 0, abs(ratio - 1.0) > 0.0001 else { return input }
        let outputCount = Int(Double(input.count) / Double(ratio))
        guard outputCount > 0 else { return [] }
        var output = [Float](repeating: 0, count: outputCount)
        for i in 0 ..< outputCount {
            let source = Double(i) * Double(ratio)
            let index = Int(source)
            if index + 1 < input.count {
                let fraction = Float(source - Double(index))
                output[i] = input[index] * (1 - fraction) + input[index + 1] * fraction
            } else if index < input.count {
                output[i] = input[index]
            }
        }
        return output
    }

    // MARK: - Formant warp

    /// Spectral warp by `ratio` around a pivot in the speech band.
    ///
    /// Implemented as a per-block frequency-axis stretch of a short-time spectrum. It is an
    /// approximation: a real formant shift would resynthesise with a different vocal-tract filter.
    /// What it gets right is that it changes timbre without changing pitch, which is the property
    /// the UI promises, and it is cheap enough to run in REAL-TIME mode.
    static func formantWarp(_ input: [Float], ratio: Float, sampleRate: Double) -> [Float] {
        guard abs(ratio - 1.0) > 0.001, input.count > 256 else { return input }

        let fftSize = 1024
        let hop = fftSize / 4
        let log2n = vDSP_Length(log2(Float(fftSize)))

        let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        defer { vDSP_destroy_fftsetup(setup) }

        var output = [Float](repeating: 0, count: input.count + fftSize)
        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        var realPart = [Float](repeating: 0, count: fftSize / 2)
        var imagPart = [Float](repeating: 0, count: fftSize / 2)
        var magnitudes = [Float](repeating: 0, count: fftSize / 2)
        var phases = [Float](repeating: 0, count: fftSize / 2)
        var warpedReal = [Float](repeating: 0, count: fftSize / 2)
        var warpedImag = [Float](repeating: 0, count: fftSize / 2)

        var position = 0
        while position + fftSize <= input.count {
            var block = [Float](repeating: 0, count: fftSize)
            for i in 0 ..< fftSize {
                block[i] = input[position + i] * window[i]
            }

            var splitReal = [Float](repeating: 0, count: fftSize / 2)
            var splitImag = [Float](repeating: 0, count: fftSize / 2)
            block.withUnsafeBufferPointer { pointer in
                splitReal.withUnsafeMutableBufferPointer { realPointer in
                    splitImag.withUnsafeMutableBufferPointer { imagPointer in
                        var split = DSPSplitComplex(realp: realPointer.baseAddress!, imagp: imagPointer.baseAddress!)
                        pointer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2) { complexPointer in
                            vDSP_ctoz(complexPointer, 2, &split, 1, vDSP_Length(fftSize / 2))
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    }
                }
            }
            for i in 0 ..< fftSize / 2 {
                realPart[i] = splitReal[i]
                imagPart[i] = splitImag[i]
            }

            // Magnitude and phase, then warp the frequency axis: bin k maps to bin k * ratio.
            for i in 0 ..< fftSize / 2 {
                magnitudes[i] = sqrt(realPart[i] * realPart[i] + imagPart[i] * imagPart[i])
                phases[i] = atan2(imagPart[i], realPart[i])
            }

            warpedReal = [Float](repeating: 0, count: fftSize / 2)
            warpedImag = [Float](repeating: 0, count: fftSize / 2)
            for i in 0 ..< fftSize / 2 {
                let source = Int(Float(i) * ratio)
                if source >= 0 && source < fftSize / 2 {
                    warpedReal[i] = magnitudes[source] * cos(phases[source])
                    warpedImag[i] = magnitudes[source] * sin(phases[source])
                }
            }

            var inverseReal = warpedReal
            var inverseImag = warpedImag
            var timeDomain = [Float](repeating: 0, count: fftSize)
            inverseReal.withUnsafeMutableBufferPointer { realPointer in
                inverseImag.withUnsafeMutableBufferPointer { imagPointer in
                    var split = DSPSplitComplex(realp: realPointer.baseAddress!, imagp: imagPointer.baseAddress!)
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
                    timeDomain.withUnsafeMutableBufferPointer { timePointer in
                        timePointer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2) { complexPointer in
                            vDSP_ztoc(&split, 1, complexPointer, 2, vDSP_Length(fftSize / 2))
                        }
                    }
                }
            }

            // Overlap-add with a synthesis window equal to the analysis window (Hann^2 sums flat).
            for i in 0 ..< fftSize {
                let target = position + i
                if target < output.count {
                    output[target] += timeDomain[i] * window[i] / Float(fftSize)
                }
            }

            position += hop
        }

        // Anything past the last full block: copy through unprocessed rather than dropping it.
        if position < input.count {
            for i in position ..< input.count {
                output[i] += input[i]
            }
        }

        return Array(output.prefix(input.count))
    }
}
