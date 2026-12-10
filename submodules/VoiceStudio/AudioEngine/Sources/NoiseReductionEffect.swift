import Foundation
import Accelerate

/// Noise gate + spectral noise reduction.
///
/// Two stages, because they solve different problems and users expect both under one "noise"
/// heading:
///
/// * The **gate** silences the gaps between words. A phone in a room has a constant noise floor;
///   gating it out means the recipient hears a clean silence rather than a hiss that rises and
///   falls with the AGC.
/// * The **reduction** stage attenuates noise *during* speech, where gating cannot help. It does
///   this by tracking a noise profile from the quietest frames and subtracting it in the frequency
///   domain with an over-subtraction factor and a spectral floor, which is the standard noise
///   suppressor and is cheap enough for REAL-TIME mode.
///
/// The noise profile is learned from the first `profileSeconds` of the recording if nothing is
/// provided, and can be supplied by the caller when it already has one (Voice Studio computes one
/// when the user taps "learn noise" on a profile).
public final class NoiseReductionEffect: AudioEffect {
    public let identifier = "noiseReduction"
    public let displayName = "Noise Reduction"

    private let queue = DispatchQueue(label: "VoiceStudio.NoiseReductionEffect")

    private var gateThresholdDB: Float = -50
    private var gateAttackMS: Float = 2
    private var gateReleaseMS: Float = 120
    private var reductionAmount: Float = 0.7
    /// Spectral floor: never attenuate below this fraction of the original, so speech is never
    /// completely hollowed out by an aggressive profile.
    private var spectralFloor: Float = 0.05
    private var enabled: Float = 1
    private var profileSeconds: Float = 0.5

    private let fftSize = 1024
    private let hop = 256

    /// Running noise magnitude estimate per bin, in linear amplitude.
    private var noiseProfile: [Float]?
    private var profileFramesCollected = 0
    private var profileFramesNeeded = 0

    private var gateEnvelopeDB: Float = -120

    public init() {}

    public var parameters: [AudioEffectParameter] {
        return [
            AudioEffectParameter(identifier: "enabled", displayName: "Enabled", range: 0 ... 1, value: self.enabled),
            AudioEffectParameter(identifier: "gateThreshold", displayName: "Gate threshold", range: -80 ... -20, value: self.gateThresholdDB, unit: "dB"),
            AudioEffectParameter(identifier: "gateAttack", displayName: "Gate attack", range: 0.5 ... 50, value: self.gateAttackMS, unit: "ms"),
            AudioEffectParameter(identifier: "gateRelease", displayName: "Gate release", range: 10 ... 1000, value: self.gateReleaseMS, unit: "ms"),
            AudioEffectParameter(identifier: "reduction", displayName: "Reduction", range: 0 ... 1, value: self.reductionAmount),
            AudioEffectParameter(identifier: "floor", displayName: "Spectral floor", range: 0 ... 0.5, value: self.spectralFloor),
            AudioEffectParameter(identifier: "profileSeconds", displayName: "Noise learn time", range: 0.1 ... 3, value: self.profileSeconds, unit: "s"),
        ]
    }

    public func setParameter(identifier: String, value: Float) {
        self.queue.sync {
            switch identifier {
            case "enabled": self.enabled = value >= 0.5 ? 1 : 0
            case "gateThreshold": self.gateThresholdDB = value
            case "gateAttack": self.gateAttackMS = max(0.1, value)
            case "gateRelease": self.gateReleaseMS = max(1, value)
            case "reduction": self.reductionAmount = min(max(value, 0), 1)
            case "floor": self.spectralFloor = min(max(value, 0), 0.9)
            case "profileSeconds": self.profileSeconds = min(max(value, 0.05), 10)
            default: break
            }
        }
    }

    public func reset() {
        self.queue.sync {
            self.noiseProfile = nil
            self.profileFramesCollected = 0
            self.profileFramesNeeded = 0
            self.gateEnvelopeDB = -120
        }
    }

    /// Seed the noise profile from a known-quiet excerpt, so a profile can carry a measured
    /// profile instead of relearning it on every message.
    public func primeProfile(samples: [Float], sampleRate: Double) {
        self.queue.sync {
            let (profile, _) = Self.computeProfile(samples: samples, fftSize: self.fftSize, hop: self.hop, frames: 8)
            self.noiseProfile = profile
            self.profileFramesCollected = Int.max
            self.profileFramesNeeded = 0
        }
    }

    public func process(_ samples: inout [Float], sampleRate: Double) {
        guard !samples.isEmpty else { return }
        let (enabled, threshold, attack, release, amount, floor, profileSeconds) = self.queue.sync {
            (self.enabled, self.gateThresholdDB, self.gateAttackMS, self.gateReleaseMS, self.reductionAmount, self.spectralFloor, self.profileSeconds)
        }
        guard enabled >= 0.5 else { return }

        let fftSize = self.fftSize
        let hop = self.hop

        // --- Stage 1: gate ---
        let attackCoef = Self.onePole(timeMS: attack, sampleRate: sampleRate)
        let releaseCoef = Self.onePole(timeMS: release, sampleRate: sampleRate)
        var envelope = self.gateEnvelopeDB
        let gateFloor = floor
        for i in 0 ..< samples.count {
            let magnitude = abs(samples[i])
            let levelDB = magnitude > 1e-9 ? 20 * log10(magnitude) : -120
            let coef = levelDB > envelope ? attackCoef : releaseCoef
            envelope = coef * envelope + (1 - coef) * levelDB
            if envelope < threshold {
                // Ramp to silence rather than stepping, which would click.
                let depth = min(max((threshold - envelope) / 12.0, 0), 1)
                samples[i] *= (1 - depth)
            }
        }
        self.gateEnvelopeDB = envelope
        _ = gateFloor

        // --- Stage 2: spectral subtraction ---
        guard amount > 0.001, samples.count >= fftSize else { return }

        let setup = vDSP_create_fftsetup(vDSP_Length(log2(Float(fftSize))), FFTRadix(kFFTRadix2))!
        defer { vDSP_destroy_fftsetup(setup) }
        let log2n = vDSP_Length(log2(Float(fftSize)))

        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        // Learn the profile from the quietest frames of the first pass if we do not have one.
        var learnedProfile: [Float]
        if let existing = self.noiseProfile, existing.count == fftSize / 2 {
            learnedProfile = existing
            self.profileFramesNeeded = 0
        } else {
            let neededFrames = max(1, Int(profileSeconds * Float(sampleRate) / Float(hop)))
            let (profile, _) = Self.computeProfile(samples: samples, fftSize: fftSize, hop: hop, frames: neededFrames)
            learnedProfile = profile
            self.profileFramesNeeded = 0
        }

        var output = [Float](repeating: 0, count: samples.count + fftSize)
        var position = 0
        while position + fftSize <= samples.count {
            var block = [Float](repeating: 0, count: fftSize)
            for i in 0 ..< fftSize {
                block[i] = samples[position + i] * window[i]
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
                let real = splitReal[i]
                let imag = splitImag[i]
                let magnitude = sqrt(real * real + imag * imag)
                let phase = magnitude > 1e-12 ? atan2(imag, real) : 0

                let noise = learnedProfile[i]
                // Over-subtraction: remove `amount` of the estimated noise, but never more than
                // leaves the spectral floor, so speech harmonics are not erased.
                let target = magnitude - amount * noise
                let floored = max(target, magnitude * floor)
                let gain = magnitude > 1e-12 ? floored / magnitude : 1

                splitReal[i] = gain * magnitude * cos(phase)
                splitImag[i] = gain * magnitude * sin(phase)
            }

            var inverseReal = splitReal
            var inverseImag = splitImag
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

            for i in 0 ..< fftSize {
                let target = position + i
                if target < output.count {
                    output[target] += timeDomain[i] * window[i]
                }
            }
            position += hop
        }

        if position < samples.count {
            for i in position ..< samples.count {
                output[i] += samples[i]
            }
        }

        samples = Array(output.prefix(samples.count))
    }

    /// Estimate the noise spectrum from the `frames` quietest windows in `samples`.
    static func computeProfile(samples: [Float], fftSize: Int, hop: Int, frames: Int) -> (profile: [Float], frameCount: Int) {
        let binCount = fftSize / 2
        var energies: [(index: Int, energy: Float)] = []
        var position = 0
        while position + fftSize <= samples.count {
            var energy: Float = 0
            for i in 0 ..< fftSize {
                let s = samples[position + i]
                energy += s * s
            }
            energies.append((position, energy))
            position += hop
        }

        guard !energies.isEmpty else {
            return ([Float](repeating: 0, count: binCount), 0)
        }

        // The quietest `frames` windows are, by definition, mostly noise.
        energies.sort { $0.energy < $1.energy }
        let take = min(max(frames, 1), energies.count)
        let chosen = energies.prefix(take)

        var profile = [Float](repeating: 0, count: binCount)
        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        let setup = vDSP_create_fftsetup(vDSP_Length(log2(Float(fftSize))), FFTRadix(kFFTRadix2))!
        defer { vDSP_destroy_fftsetup(setup) }
        let log2n = vDSP_Length(log2(Float(fftSize)))

        for entry in chosen {
            var block = [Float](repeating: 0, count: fftSize)
            for i in 0 ..< fftSize {
                block[i] = samples[entry.index + i] * window[i]
            }
            var splitReal = [Float](repeating: 0, count: binCount)
            var splitImag = [Float](repeating: 0, count: binCount)
            block.withUnsafeBufferPointer { pointer in
                splitReal.withUnsafeMutableBufferPointer { realPointer in
                    splitImag.withUnsafeMutableBufferPointer { imagPointer in
                        var split = DSPSplitComplex(realp: realPointer.baseAddress!, imagp: imagPointer.baseAddress!)
                        pointer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: binCount) { complexPointer in
                            vDSP_ctoz(complexPointer, 2, &split, 1, vDSP_Length(binCount))
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                    }
                }
            }
            for i in 0 ..< binCount {
                let magnitude = sqrt(splitReal[i] * splitReal[i] + splitImag[i] * splitImag[i])
                profile[i] += magnitude
            }
        }

        let divisor = Float(take)
        for i in 0 ..< binCount {
            profile[i] /= divisor
        }
        return (profile, take)
    }

    private static func onePole(timeMS: Float, sampleRate: Double) -> Float {
        let seconds = max(Double(timeMS), 0.01) / 1000.0
        return Float(exp(-1.0 / max(seconds * sampleRate, 1.0)))
    }
}
