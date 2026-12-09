import Foundation
import Accelerate

/// Removes silence from a recording.
///
/// The only effect in Voice Studio that changes duration, and therefore the only one that cannot
/// run in a streaming pipeline: it has to see the whole signal to decide which gaps are gaps.
///
/// It is careful about *which* silence it removes. Cutting every sample below a threshold turns
/// natural pauses between clauses into an unnaturally rapid delivery, so a minimum gap length and a
/// hold time around each cut are applied — the gap must be longer than `minimumGapMS` before it is
/// a candidate, and `holdMS` of audio either side is kept so words do not start abruptly.
public final class SilenceTrimEffect: AudioEffect {
    public let identifier = "silenceTrim"
    public let displayName = "Remove Silence"

    private let queue = DispatchQueue(label: "VoiceStudio.SilenceTrimEffect")

    private var thresholdDB: Float = -45
    private var minimumGapMS: Float = 600
    private var holdMS: Float = 120
    private var enabled: Float = 0

    public init() {}

    public var parameters: [AudioEffectParameter] {
        return [
            AudioEffectParameter(identifier: "enabled", displayName: "Enabled", range: 0 ... 1, value: self.enabled),
            AudioEffectParameter(identifier: "threshold", displayName: "Threshold", range: -80 ... -20, value: self.thresholdDB, unit: "dB"),
            AudioEffectParameter(identifier: "minimumGap", displayName: "Minimum gap", range: 100 ... 3000, value: self.minimumGapMS, unit: "ms"),
            AudioEffectParameter(identifier: "hold", displayName: "Keep around cuts", range: 0 ... 500, value: self.holdMS, unit: "ms"),
        ]
    }

    public func setParameter(identifier: String, value: Float) {
        self.queue.sync {
            switch identifier {
            case "enabled": self.enabled = value >= 0.5 ? 1 : 0
            case "threshold": self.thresholdDB = value
            case "minimumGap": self.minimumGapMS = max(0, value)
            case "hold": self.holdMS = max(0, value)
            default: break
            }
        }
    }

    public func reset() {}

    public var changesDuration: Bool {
        return self.queue.sync { self.enabled >= 0.5 }
    }

    public func process(_ samples: inout [Float], sampleRate: Double) {
        guard !samples.isEmpty else { return }
        let (enabled, threshold, minimumGapMS, holdMS) = self.queue.sync {
            (self.enabled, self.thresholdDB, self.minimumGapMS, self.holdMS)
        }
        guard enabled >= 0.5 else { return }

        let thresholdLinear = pow(10.0, threshold / 20.0)
        let holdSamples = Int(holdMS * Float(sampleRate) / 1000.0)
        let minimumGapSamples = Int(minimumGapMS * Float(sampleRate) / 1000.0)

        // Classify each sample as silent by its absolute level. A per-sample decision would chop
        // the decay of a vowel, so a sample counts as silent only if it is below the threshold —
        // the minimum-gap rule below is what prevents chopping.
        var silent = [Bool](repeating: false, count: samples.count)
        for i in 0 ..< samples.count {
            silent[i] = abs(samples[i]) < thresholdLinear
        }

        // Find runs of silence. A run that touches the start or the end is a lead-in or lead-out,
        // not a pause between words: those are removed regardless of length, because nobody wants a
        // message that begins with two seconds of nothing. An interior run only goes when it is
        // longer than the minimum gap, and `holdSamples` of it is kept on each side so the cut
        // lands in silence rather than mid-syllable.
        var keepMask = [Bool](repeating: true, count: samples.count)
        var index = 0
        while index < samples.count {
            guard silent[index] else {
                index += 1
                continue
            }
            let runStart = index
            while index < samples.count && silent[index] {
                index += 1
            }
            let runEnd = index

            let touchesLeadingEdge = runStart == 0
            let touchesTrailingEdge = runEnd == samples.count
            let longEnough = (runEnd - runStart) >= minimumGapSamples
            guard touchesLeadingEdge || touchesTrailingEdge || longEnough else {
                continue
            }

            let keepFrom = touchesLeadingEdge ? runStart : min(runStart + holdSamples, runEnd)
            let keepTo = touchesTrailingEdge ? runEnd : max(runEnd - holdSamples, runStart)
            if keepFrom < keepTo {
                for i in keepFrom ..< keepTo {
                    keepMask[i] = false
                }
            }
        }

        var result: [Float] = []
        result.reserveCapacity(samples.count)
        for i in 0 ..< samples.count where keepMask[i] {
            result.append(samples[i])
        }
        samples = result
    }
}

/// Changes playback speed without changing pitch.
///
/// Telegram's own voice-message player has no speed control, so this is applied at processing time:
/// the user picks 1.25x, the samples are time-scaled here, and the message is sent already faster.
/// It uses the same SOLA grain machinery as the pitch shifter with the roles reversed — the grain
/// spacing changes while the grain content does not — which is why a sped-up message keeps its
/// natural pitch.
public final class SpeedEffect: AudioEffect {
    public let identifier = "speed"
    public let displayName = "Speed"

    private let queue = DispatchQueue(label: "VoiceStudio.SpeedEffect")

    private var speed: Float = 1.0
    private var enabled: Float = 0

    public init() {}

    public var parameters: [AudioEffectParameter] {
        return [
            AudioEffectParameter(identifier: "enabled", displayName: "Enabled", range: 0 ... 1, value: self.enabled),
            AudioEffectParameter(identifier: "speed", displayName: "Speed", range: 0.5 ... 3.0, value: self.speed, unit: "x"),
        ]
    }

    public func setParameter(identifier: String, value: Float) {
        self.queue.sync {
            switch identifier {
            case "enabled": self.enabled = value >= 0.5 ? 1 : 0
            case "speed": self.speed = min(max(value, 0.25), 4.0)
            default: break
            }
        }
    }

    public func reset() {}

    public var changesDuration: Bool {
        return self.queue.sync { self.enabled >= 0.5 && abs(self.speed - 1.0) > 0.001 }
    }

    public func process(_ samples: inout [Float], sampleRate: Double) {
        guard !samples.isEmpty else { return }
        let (enabled, speed) = self.queue.sync { (self.enabled, self.speed) }
        guard enabled >= 0.5, abs(speed - 1.0) > 0.001 else { return }

        // Time-scale with SOLA so pitch is preserved: the same grains, read at a different rate.
        // `solaPitchShift` moves the input pointer by hop/ratio while emitting hop per frame, so
        // asking for ratio = 1/speed produces the faster output with unchanged grain content.
        samples = PitchShiftEffect.solaPitchShift(samples, ratio: 1.0 / speed)
    }
}
