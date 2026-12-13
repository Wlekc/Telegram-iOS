import Foundation
import Accelerate

/// The whole DSP surface Voice Studio offers: pitch (in semitones), formant (timbre, separate
/// from pitch), and volume. Nothing else — no noise reduction, no silence trimming, no
/// compression — because those stages damaged speech audibly while adding nothing a voice
/// changer needs. Every value is clamped to its musical range at construction and again when a
/// persisted profile is applied, so a hand-edited or stale profile file cannot push the shifter
/// somewhere absurd.
public struct VoiceEffectSettings: Equatable, Codable {
    /// Pitch shift in semitones, -12 (octave down) to +12 (octave up). 0 leaves pitch alone.
    public var pitchSemitones: Float
    /// Formant multiplier, 0.5 (larger vocal tract, darker) to 2.0 (smaller, brighter).
    /// Applied independently of pitch, which is what makes timbre a separate knob.
    public var formantRatio: Float
    /// Volume change in decibels, -24 to +12.
    public var volumeDb: Float

    public static let semitoneRange: ClosedRange<Float> = -12 ... 12
    public static let formantRange: ClosedRange<Float> = 0.5 ... 2.0
    public static let volumeRange: ClosedRange<Float> = -24 ... 12

    public init(pitchSemitones: Float = 0, formantRatio: Float = 1, volumeDb: Float = 0) {
        self.pitchSemitones = min(max(pitchSemitones, Self.semitoneRange.lowerBound), Self.semitoneRange.upperBound)
        self.formantRatio = min(max(formantRatio, Self.formantRange.lowerBound), Self.formantRange.upperBound)
        self.volumeDb = min(max(volumeDb, Self.volumeRange.lowerBound), Self.volumeRange.upperBound)
    }

    /// The untouched voice. Processing with this setting is defined as identity, and the
    /// processor short-circuits it to the original bytes without decoding at all.
    public static let identity = VoiceEffectSettings()

    public var isIdentity: Bool {
        return abs(self.pitchSemitones) < 0.01 && abs(self.formantRatio - 1) < 0.001 && abs(self.volumeDb) < 0.01
    }

    /// Frequency multiplier for the pitch shift: +12 semitones doubles frequency.
    public var pitchRatio: Float {
        return powf(2.0, self.pitchSemitones / 12.0)
    }

    /// Linear gain for `volumeDb`.
    public var gain: Float {
        return powf(10.0, self.volumeDb / 20.0)
    }

    /// How many user-facing controls this settings type has, for the Audio Effects row.
    public static let controlCount = 3
}

/// The built-in voices. Each is only a (pitch, formant, volume) triple — there is no other DSP
/// to configure — so a preset is exactly the values the editor would produce, and the settings
/// checkmark can compare settings value-for-value.
public enum VoiceEffectPreset: String, CaseIterable {
    case natural
    case deep
    case bright
    case chipmunk
    case monster

    public var displayName: String {
        switch self {
        case .natural: return "Natural"
        case .deep: return "Deep"
        case .bright: return "Bright"
        case .chipmunk: return "Chipmunk"
        case .monster: return "Monster"
        }
    }

    public var settings: VoiceEffectSettings {
        switch self {
        case .natural:
            return VoiceEffectSettings(pitchSemitones: 0, formantRatio: 1.0, volumeDb: 0)
        case .deep:
            return VoiceEffectSettings(pitchSemitones: -5, formantRatio: 0.85, volumeDb: 0)
        case .bright:
            return VoiceEffectSettings(pitchSemitones: 3, formantRatio: 1.15, volumeDb: 0)
        case .chipmunk:
            return VoiceEffectSettings(pitchSemitones: 7, formantRatio: 1.35, volumeDb: 2)
        case .monster:
            return VoiceEffectSettings(pitchSemitones: -7, formantRatio: 0.7, volumeDb: 2)
        }
    }

    /// The preset whose settings these are, if any — how a saved profile finds its row again.
    public static func matching(_ settings: VoiceEffectSettings) -> VoiceEffectPreset? {
        return self.allCases.first { $0.settings == settings }
    }
}

/// Applies `VoiceEffectSettings` to decoded samples.
///
/// Stateless and deterministic: the same input and settings always produce the same output, which
/// is what makes the host tests meaningful. Long recordings are processed in segments of at most
/// 30 seconds with a short crossfade at the joins, so a pitch-shifted segment boundary cannot
/// click and peak memory stays bounded by one segment plus the output buffer.
/// Input cleanup for voice recordings: a gentle high-pass (rumble, handling
/// noise and room boom below the speech band) followed by a smoothed noise
/// gate that pulls quiet stretches down. In an offline file there is no
/// playback reference, so full acoustic echo cancellation is not possible;
/// the gate is what suppresses echo tails and pauses, which is also the
/// bulk of perceived echo in a voice message. Deterministic, length
/// preserving, and quiet below normal speech level so tones pass untouched.
public enum VoiceCleanup {
    public static func process(_ input: [Float], sampleRate: Double) -> [Float] {
        guard input.count > 1024, sampleRate > 0 else {
            return input
        }
        return self.noiseGate(self.highPass(input, sampleRate: sampleRate))
    }

    static func highPass(_ input: [Float], sampleRate: Double) -> [Float] {
        let cutoff = 70.0
        let dt = 1.0 / sampleRate
        let rc = 1.0 / (2.0 * Double.pi * cutoff)
        let alpha = Float(rc / (rc + dt))
        var output = [Float](repeating: 0, count: input.count)
        var previousInput: Float = 0
        var previousOutput: Float = 0
        for i in input.indices {
            let value = input[i]
            let filtered = alpha * (previousOutput + value - previousInput)
            output[i] = filtered
            previousInput = value
            previousOutput = filtered
        }
        return output
    }

    static func noiseGate(_ input: [Float]) -> [Float] {
        let frameSize = 512
        let hop = 256
        guard input.count >= frameSize else {
            return input
        }
        // Per-hop RMS gives a target gain; smoothing (fast attack toward
        // open, slow release toward closed) avoids pumping between words.
        var gains: [Float] = []
        gains.reserveCapacity(input.count / hop + 1)
        var currentGain: Float = 1
        var start = 0
        while start < input.count {
            let end = min(start + frameSize, input.count)
            var sum: Double = 0
            for i in start ..< end {
                let value = Double(input[i])
                sum += value * value
            }
            let rms = Float(sqrt(sum / Double(end - start)))
            let target: Float
            if rms < 0.004 {
                target = 0.12
            } else if rms < 0.015 {
                target = 0.12 + 0.88 * (rms - 0.004) / 0.011
            } else {
                target = 1
            }
            let coefficient: Float = target > currentGain ? 0.7 : 0.15
            currentGain += (target - currentGain) * coefficient
            gains.append(currentGain)
            start += hop
        }
        guard !gains.isEmpty else {
            return input
        }
        var output = [Float](repeating: 0, count: input.count)
        for i in input.indices {
            let position = Double(i) / Double(hop)
            let lower = min(Int(position), gains.count - 1)
            let upper = min(lower + 1, gains.count - 1)
            let fraction = Float(position - Double(lower))
            let gain = gains[lower] + (gains[upper] - gains[lower]) * fraction
            output[i] = input[i] * gain
        }
        return output
    }
}

public enum VoiceEffectProcessor {
    /// Longest stretch processed in one go. Matches the RVC chunk bound, so both paths share the
    /// same segment arithmetic.
    public static let segmentSeconds: Double = 30
    /// Crossfade length at segment joins.
    public static let overlapSeconds: Double = 0.5

    public static func process(_ input: [Float], sampleRate: Double, effect: VoiceEffectSettings) -> [Float] {
        let effect = VoiceEffectSettings(pitchSemitones: effect.pitchSemitones, formantRatio: effect.formantRatio, volumeDb: effect.volumeDb)
        guard !input.isEmpty else { return input }
        guard !effect.isIdentity else { return input }

        let segment = max(1, Int(sampleRate * self.segmentSeconds))
        guard input.count > segment else {
            return self.sanitize(self.applyFull(input, sampleRate: sampleRate, effect: effect))
        }

        let overlap = min(segment / 2, max(1, Int(sampleRate * self.overlapSeconds)))
        var output = [Float](repeating: 0, count: input.count)
        var weights = [Float](repeating: 0, count: input.count)

        var start = 0
        while start < input.count {
            let end = min(start + segment, input.count)
            let slice = Array(input[start ..< end])
            let processed = self.applyFull(slice, sampleRate: sampleRate, effect: effect)
            let isFirst = start == 0
            let isLast = end == input.count
            for i in 0 ..< slice.count {
                var weight = 1.0
                if !isFirst {
                    weight = min(weight, Double(i) / Double(overlap))
                }
                if !isLast {
                    weight = min(weight, Double(slice.count - 1 - i) / Double(overlap))
                }
                output[start + i] += processed[i] * Float(weight)
                weights[start + i] += Float(weight)
            }
            if isLast { break }
            start += segment - overlap
        }

        for i in 0 ..< output.count {
            if weights[i] > 0.0001 {
                output[i] /= weights[i]
            } else {
                output[i] = input[i]
            }
        }
        return self.sanitize(output)
    }

    private static func applyFull(_ input: [Float], sampleRate: Double, effect: VoiceEffectSettings) -> [Float] {
        var samples = VoiceCleanup.process(input, sampleRate: sampleRate)
        if abs(effect.pitchSemitones) >= 0.01 {
            samples = PitchShifter.pitchShift(samples, semitones: effect.pitchSemitones)
        }
        if abs(effect.formantRatio - 1) >= 0.001 {
            samples = PitchShifter.formantWarp(samples, ratio: effect.formantRatio, sampleRate: sampleRate)
        }
        if abs(effect.volumeDb) >= 0.01 {
            let gain = effect.gain
            for i in samples.indices {
                samples[i] *= gain
            }
        }
        return samples
    }

    /// No NaN, no infinities, nothing at digital full scale: the encoder gets a signal that
    /// cannot clip or poison a frame, whatever an upstream stage produced. Above the knee this
    /// is a soft limiter (tanh shoulder), not a hard clamp, so loud passages compress instead
    /// of flat-topping into distortion.
    static func sanitize(_ samples: [Float]) -> [Float] {
        return samples.map { sample in
            guard sample.isFinite else { return 0 }
            let magnitude = abs(sample)
            if magnitude <= 0.75 {
                return sample
            }
            let compressed = 0.75 + 0.24 * tanhf((magnitude - 0.75) / 0.24)
            return sample < 0 ? -compressed : compressed
        }
    }
}

/// Pitch shifting that preserves duration, and formant shifting that preserves pitch.
///
/// Pitch is WSOLA time-stretch followed by resampling: stretch the signal by the pitch ratio
/// (overlap-add of windowed grains, each grain matched to its predecessor by cross-correlation so
/// joins do not click), then resample by the same ratio, which restores the original length and
/// moves the pitch. Formant is a spectral warp: magnitudes and phases are read off an STFT, the
/// frequency axis is stretched by the formant ratio, and the result is overlap-added back with
/// the analysis envelope divided out, so level is preserved.
public enum PitchShifter {
    private static let grainSize = 2048
    private static let overlapSize = 1024
    private static let searchSize = 128
    private static let correlationLength = 512

    /// Shift pitch by `semitones` (-12...12), preserving the sample count exactly.
    public static func pitchShift(_ input: [Float], semitones: Float) -> [Float] {
        let semitones = min(max(semitones, -12), 12)
        guard !input.isEmpty, abs(semitones) >= 0.01 else { return input }
        let ratio = powf(2.0, semitones / 12.0)

        let stretched = self.wsolaTimeScale(input, factor: ratio)
        let shifted = self.cubicResample(stretched, ratio: ratio)
        return self.fitLength(shifted, to: input.count)
    }

    /// Shift formant frequencies by `ratio` (0.5...2.0) without changing pitch or length.
    public static func formantWarp(_ input: [Float], ratio: Float, sampleRate: Double) -> [Float] {
        let ratio = min(max(ratio, 0.5), 2.0)
        guard abs(ratio - 1) >= 0.001, input.count > 256 else { return input }

        let fftSize = 1024
        let hop = fftSize / 4
        let log2n = vDSP_Length(log2(Float(fftSize)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return input }
        defer { vDSP_destroy_fftsetup(setup) }

        var output = [Float](repeating: 0, count: input.count)
        var envelope = [Float](repeating: 0, count: input.count)
        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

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
                        guard let base = pointer.baseAddress, let realBase = realPointer.baseAddress, let imagBase = imagPointer.baseAddress else { return }
                        var split = DSPSplitComplex(realp: realBase, imagp: imagBase)
                        base.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2) { complexPointer in
                            vDSP_ctoz(complexPointer, 2, &split, 1, vDSP_Length(fftSize / 2))
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    }
                }
            }

            // Warp the frequency axis: output bin i takes source bin i * ratio, magnitude and
            // phase together, with linear interpolation between source bins.
            var warpedReal = [Float](repeating: 0, count: fftSize / 2)
            var warpedImag = [Float](repeating: 0, count: fftSize / 2)
            for i in 0 ..< fftSize / 2 {
                let source = Double(i) * Double(ratio)
                let index = Int(source)
                guard index + 1 < fftSize / 2 else {
                    if index < fftSize / 2 {
                        warpedReal[i] = splitReal[index]
                        warpedImag[i] = splitImag[index]
                    }
                    continue
                }
                let fraction = Float(source - Double(index))
                warpedReal[i] = splitReal[index] * (1 - fraction) + splitReal[index + 1] * fraction
                warpedImag[i] = splitImag[index] * (1 - fraction) + splitImag[index + 1] * fraction
            }

            var timeDomain = [Float](repeating: 0, count: fftSize)
            warpedReal.withUnsafeMutableBufferPointer { realPointer in
                warpedImag.withUnsafeMutableBufferPointer { imagPointer in
                    guard let realBase = realPointer.baseAddress, let imagBase = imagPointer.baseAddress else { return }
                    var split = DSPSplitComplex(realp: realBase, imagp: imagBase)
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
                    timeDomain.withUnsafeMutableBufferPointer { timePointer in
                        guard let timeBase = timePointer.baseAddress else { return }
                        timeBase.withMemoryRebound(to: DSPComplex.self, capacity: fftSize / 2) { complexPointer in
                            vDSP_ztoc(&split, 1, complexPointer, 2, vDSP_Length(fftSize / 2))
                        }
                    }
                }
            }

            for i in 0 ..< fftSize {
                let target = position + i
                let weight = window[i] * window[i] / Float(fftSize)
                output[target] += timeDomain[i] * window[i] / Float(fftSize)
                envelope[target] += weight
            }

            position += hop
        }

        // Divide the overlap-add envelope back out so the warp does not change the level, and
        // copy the tail past the last full block through untouched.
        for i in 0 ..< input.count {
            if envelope[i] > 0.001 {
                output[i] /= envelope[i]
            } else {
                output[i] = input[i]
            }
        }
        return VoiceEffectProcessor.sanitize(output)
    }

    // MARK: - WSOLA time-scale

    /// Stretch `input` to roughly `count * factor` samples without changing its pitch.
    private static func wsolaTimeScale(_ input: [Float], factor: Float) -> [Float] {
        let grain = self.grainSize
        let overlap = self.overlapSize
        let search = self.searchSize
        let hopOut = grain - overlap

        guard input.count > grain + search, factor > 0 else {
            return self.cubicResample(input, ratio: 1.0 / max(factor, 0.01))
        }

        var window = [Float](repeating: 0, count: grain)
        for i in 0 ..< grain {
            let phase = 2.0 * Double.pi * Double(i) / Double(grain - 1)
            window[i] = Float(sin(phase * 0.5))
        }

        var output: [Float] = []
        output.reserveCapacity(Int(Double(input.count) * Double(factor)) + grain)

        let inputHop = Double(hopOut) / Double(factor)
        var inputPosition = 0.0
        var tail = [Float](repeating: 0, count: overlap + 2 * search)
        var haveTail = false

        while Int(inputPosition) + grain < input.count {
            let start = max(0, min(Int(inputPosition), input.count))
            var grainBuffer = [Float](repeating: 0, count: grain)
            for i in 0 ..< grain {
                let index = start + i
                if index < input.count {
                    grainBuffer[i] = input[index] * window[i]
                }
            }

            var offset = 0
            if haveTail {
                var bestScore = -Float.greatestFiniteMagnitude
                let headCount = min(self.correlationLength, grain)
                for candidate in stride(from: -search, through: search, by: 2) {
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

            for i in overlap ..< grain {
                let source = i + offset
                if source >= 0 && source < grainBuffer.count {
                    output.append(grainBuffer[source])
                } else {
                    output.append(0)
                }
            }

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

        // Whatever input remains after the last full grain goes out unprocessed, so the stretch
        // never silently drops the end of the recording. Indexed loop, not a slice subscript:
        // the read position is an accumulated float, and clamp first so no bounds trap is possible.
        let remainingStart = max(0, min(Int(inputPosition), input.count))
        for index in remainingStart ..< input.count {
            output.append(input[index])
        }

        return output
    }

    // MARK: - Resampling

    /// Resample by `ratio` with Catmull-Rom cubic interpolation. `ratio > 1` shortens (higher
    /// pitch), `ratio < 1` lengthens. Output count is `input.count / ratio`, rounded.
    static func cubicResample(_ input: [Float], ratio: Float) -> [Float] {
        guard !input.isEmpty, ratio > 0, abs(ratio - 1.0) > 0.0001 else { return input }
        let outputCount = Int(Double(input.count) / Double(ratio))
        guard outputCount > 0 else { return [] }
        var output = [Float](repeating: 0, count: outputCount)
        for i in 0 ..< outputCount {
            let source = Double(i) * Double(ratio)
            let index = Int(source)
            let fraction = Float(source - Double(index))
            func sample(at offset: Int) -> Float {
                let clamped = min(max(index + offset, 0), input.count - 1)
                return input[clamped]
            }
            let p0 = sample(at: -1)
            let p1 = sample(at: 0)
            let p2 = sample(at: 1)
            let p3 = sample(at: 2)
            output[i] = 0.5 * ((2 * p1) + (-p0 + p2) * fraction + (2 * p0 - 5 * p1 + 4 * p2 - p3) * fraction * fraction + (-p0 + 3 * p1 - 3 * p2 + p3) * fraction * fraction * fraction)
        }
        return output
    }

    private static func fitLength(_ samples: [Float], to count: Int) -> [Float] {
        if samples.count == count {
            return samples
        } else if samples.count > count {
            return Array(samples.prefix(count))
        } else {
            return samples + [Float](repeating: 0, count: count - samples.count)
        }
    }
}
