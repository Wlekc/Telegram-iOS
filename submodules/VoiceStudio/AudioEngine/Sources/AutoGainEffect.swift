import Foundation
import Accelerate

/// Automatic gain control and intelligibility ("clarity") processing.
///
/// These are separate effects in the UI but share a measurement — the loudness of the signal over a
/// window — so they live in one file.
///
/// **AutoGain** matches the recording's long-term loudness to a target LUFS-ish level. Telegram
/// does no loudness normalisation of its own, so a message recorded in a quiet room and one
/// recorded on a street end up at very different volumes in the recipient's ear; this is what
/// fixes that.
///
/// **Clarity** raises speech intelligibility without raising overall volume: it de-emphasises the
/// low end that carries only rumble, adds a presence lift where consonants live, and applies a
/// gentle upward expansion so quiet consonants are not buried. It is deliberately *not* a
/// distortion — the target is "easier to understand in a noisy place", not "louder".
public final class AutoGainEffect: AudioEffect {
    public let identifier = "autoGain"
    public let displayName = "Auto Gain"

    private let queue = DispatchQueue(label: "VoiceStudio.AutoGainEffect")

    /// Target RMS in dBFS. -20 dBFS is a comfortable level for speech on a phone speaker; it leaves
    /// headroom so the compressor that follows does not have to work.
    private var targetDB: Float = -20
    /// How fast the gain may change, in dB per second. Slow enough to be inaudible as a pump.
    private var maxRateDBPerSecond: Float = 6
    private var maxGainDB: Float = 24
    private var maxCutDB: Float = 18
    private var enabled: Float = 1

    private var currentGainDB: Float = 0
    private var lastRate: Double = 44100
    private var rmsWindow: [Float] = []
    private var rmsIndex = 0

    public init() {}

    public var parameters: [AudioEffectParameter] {
        return [
            AudioEffectParameter(identifier: "enabled", displayName: "Enabled", range: 0 ... 1, value: self.enabled),
            AudioEffectParameter(identifier: "target", displayName: "Target level", range: -40 ... -8, value: self.targetDB, unit: "dBFS"),
            AudioEffectParameter(identifier: "rate", displayName: "Speed", range: 0.5 ... 30, value: self.maxRateDBPerSecond, unit: "dB/s"),
            AudioEffectParameter(identifier: "maxGain", displayName: "Max boost", range: 0 ... 36, value: self.maxGainDB, unit: "dB"),
            AudioEffectParameter(identifier: "maxCut", displayName: "Max cut", range: 0 ... 30, value: self.maxCutDB, unit: "dB"),
        ]
    }

    public func setParameter(identifier: String, value: Float) {
        self.queue.sync {
            switch identifier {
            case "enabled": self.enabled = value >= 0.5 ? 1 : 0
            case "target": self.targetDB = value
            case "rate": self.maxRateDBPerSecond = max(0.1, value)
            case "maxGain": self.maxGainDB = max(0, value)
            case "maxCut": self.maxCutDB = max(0, value)
            default: break
            }
        }
    }

    public func reset() {
        self.queue.sync {
            self.currentGainDB = 0
            self.rmsWindow.removeAll(keepingCapacity: true)
            self.rmsIndex = 0
        }
    }

    /// The gain the effect would apply to a signal at `levelDB` — the static control curve, exposed
    /// so tests can pin it without running audio through it.
    public func targetGainDB(forLevel levelDB: Float) -> Float {
        let desired = self.targetDB - levelDB
        return min(max(desired, -self.maxCutDB), self.maxGainDB)
    }

    public func process(_ samples: inout [Float], sampleRate: Double) {
        guard !samples.isEmpty else { return }
        let (enabled, rate, maxGain, maxCut) = self.queue.sync {
            (self.enabled, self.maxRateDBPerSecond, self.maxGainDB, self.maxCutDB)
        }
        guard enabled >= 0.5 else { return }

        self.lastRate = sampleRate

        // Block RMS: the window is ~50 ms, long enough to average a syllable, short enough to track
        // a speaker who changes distance from the mic.
        let windowSize = max(Int(sampleRate * 0.05), 64)
        if self.rmsWindow.count != windowSize {
            self.rmsWindow = [Float](repeating: 0, count: windowSize)
            self.rmsIndex = 0
        }

        let maxStepDB = rate * Float(samples.count) / Float(sampleRate)
        let gainLimit = maxGain
        let cutLimit = maxCut

        var gainDB = self.queue.sync { self.currentGainDB }

        let blockSize = 256
        var index = 0
        while index < samples.count {
            let end = min(index + blockSize, samples.count)

            // Feed the window and measure.
            var sumSquares: Float = 0
            for i in index ..< end {
                let s = samples[i]
                sumSquares += s * s
                self.rmsWindow[self.rmsIndex] = s
                self.rmsIndex = (self.rmsIndex + 1) % windowSize
            }
            let count = Float(end - index)
            let meanSquare = sumSquares / max(count, 1)
            let levelDB = meanSquare > 1e-12 ? 10 * log10(meanSquare) : -120

            let desired = self.targetDB - levelDB
            let clamped = min(max(desired, -cutLimit), gainLimit)

            // Move toward the target by at most `maxStepDB`, so a sudden silence does not make the
            // gain snap up and then audibly recover.
            let delta = clamped - gainDB
            let step = min(max(delta, -maxStepDB), maxStepDB)
            gainDB += step

            let linear = pow(10.0, gainDB / 20.0)
            for i in index ..< end {
                samples[i] *= linear
            }
            index = end
        }

        self.queue.sync { self.currentGainDB = gainDB }
    }
}

/// Intelligibility processing: rumble removal, presence lift, and upward expansion of quiet
/// consonants. Runs after the EQ in a chain so the user can shape the tone first and then apply
/// clarity as a finishing stage.
public final class ClarityEffect: AudioEffect {
    public let identifier = "clarity"
    public let displayName = "Clarity"

    private let queue = DispatchQueue(label: "VoiceStudio.ClarityEffect")

    private var amount: Float = 0.5
    private var enabled: Float = 0

    private let rumbleFilter = BiquadFilter()
    private let presenceFilter = BiquadFilter()
    private var configuredForRate: Double = 0
    private var upwardExpansionDB: Float = 0

    public init() {}

    public var parameters: [AudioEffectParameter] {
        return [
            AudioEffectParameter(identifier: "enabled", displayName: "Enabled", range: 0 ... 1, value: self.enabled),
            AudioEffectParameter(identifier: "amount", displayName: "Amount", range: 0 ... 1, value: self.amount),
        ]
    }

    public func setParameter(identifier: String, value: Float) {
        self.queue.sync {
            switch identifier {
            case "enabled": self.enabled = value >= 0.5 ? 1 : 0
            case "amount": self.amount = min(max(value, 0), 1)
            default: break
            }
        }
    }

    public func reset() {
        self.queue.sync {
            self.rumbleFilter.reset()
            self.presenceFilter.reset()
        }
    }

    public func process(_ samples: inout [Float], sampleRate: Double) {
        guard !samples.isEmpty else { return }
        let (enabled, amount) = self.queue.sync { (self.enabled, self.amount) }
        guard enabled >= 0.5, amount > 0.001 else { return }

        self.queue.sync {
            if self.configuredForRate != sampleRate {
                self.configuredForRate = sampleRate
                // Cut below 120 Hz — handling noise and breath, neither of which carries meaning.
                self.rumbleFilter.design(.highPass, frequency: 120, sampleRate: sampleRate, q: 0.7071)
                // Lift around 3.5 kHz, where the consonants that carry word identity live.
                self.presenceFilter.design(.peaking, frequency: 3500, sampleRate: sampleRate, q: 1.2, gainDB: 4 * amount)
            }

            self.rumbleFilter.process(&samples)
            self.presenceFilter.process(&samples)

            // Upward expansion: below a quiet threshold, attenuate slightly so the gap between
            // speech and the noise floor widens. This is the opposite of a compressor and is what
            // makes whispered consonants audible without raising the whole message.
            let thresholdDB: Float = -35
            let expansion = amount * 6
            for i in 0 ..< samples.count {
                let magnitude = abs(samples[i])
                guard magnitude > 1e-9 else { continue }
                let levelDB = 20 * log10(magnitude)
                if levelDB < thresholdDB {
                    let depth = min((thresholdDB - levelDB) / 20.0, 1)
                    let attenuationDB = -expansion * depth
                    samples[i] *= pow(10.0, attenuationDB / 20.0)
                }
            }
        }
    }
}
