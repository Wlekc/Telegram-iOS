import Foundation
import Accelerate

/// Algorithmic reverb: a Schroeder bank of comb filters into two allpass stages.
///
/// Chosen over a convolution reverb because a room impulse long enough to sound real is hundreds of
/// kilobytes and convolution at speech lengths is expensive on the battery; a Schroeder bank gives
/// a believable small-room tail for a fraction of the cost, and its parameters (room size, damping,
/// wet level) map directly onto what the UI offers.
public final class ReverbEffect: AudioEffect {
    public let identifier = "reverb"
    public let displayName = "Reverb"

    private let queue = DispatchQueue(label: "VoiceStudio.ReverbEffect")

    private var roomSize: Float = 0.4
    private var damping: Float = 0.3
    private var wetLevel: Float = 0.2
    private var dryLevel: Float = 1.0
    private var preDelayMS: Float = 10
    private var enabled: Float = 0

    /// Comb delays in samples at 48 kHz, chosen to be mutually prime so their reflections do not
    /// line up into a distinct slap.
    private static let combDelays = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
    private static let allpassDelays = [556, 441]

    private var combBuffers: [[Float]] = []
    private var combIndex: [Int] = []
    private var combFilterState: [Float] = []
    private var allpassBuffers: [[Float]] = []
    private var allpassIndex: [Int] = []
    private var preDelayBuffer: [Float] = []
    private var preDelayIndex = 0
    private var configuredForRate: Double = 0

    public init() {}

    public var parameters: [AudioEffectParameter] {
        return [
            AudioEffectParameter(identifier: "enabled", displayName: "Enabled", range: 0 ... 1, value: self.enabled),
            AudioEffectParameter(identifier: "roomSize", displayName: "Room size", range: 0 ... 1, value: self.roomSize),
            AudioEffectParameter(identifier: "damping", displayName: "Damping", range: 0 ... 1, value: self.damping),
            AudioEffectParameter(identifier: "wet", displayName: "Wet", range: 0 ... 1, value: self.wetLevel),
            AudioEffectParameter(identifier: "dry", displayName: "Dry", range: 0 ... 1, value: self.dryLevel),
            AudioEffectParameter(identifier: "preDelay", displayName: "Pre-delay", range: 0 ... 100, value: self.preDelayMS, unit: "ms"),
        ]
    }

    public func setParameter(identifier: String, value: Float) {
        self.queue.sync {
            switch identifier {
            case "enabled": self.enabled = value >= 0.5 ? 1 : 0
            case "roomSize": self.roomSize = min(max(value, 0), 1)
            case "damping": self.damping = min(max(value, 0), 1)
            case "wet": self.wetLevel = min(max(value, 0), 1)
            case "dry": self.dryLevel = min(max(value, 0), 1)
            case "preDelay": self.preDelayMS = min(max(value, 0), 200)
            default: break
            }
        }
    }

    public func reset() {
        self.queue.sync {
            for i in 0 ..< self.combBuffers.count {
                for j in 0 ..< self.combBuffers[i].count {
                    self.combBuffers[i][j] = 0
                }
                self.combIndex[i] = 0
                self.combFilterState[i] = 0
            }
            for i in 0 ..< self.allpassBuffers.count {
                for j in 0 ..< self.allpassBuffers[i].count {
                    self.allpassBuffers[i][j] = 0
                }
                self.allpassIndex[i] = 0
            }
            for i in 0 ..< self.preDelayBuffer.count {
                self.preDelayBuffer[i] = 0
            }
            self.preDelayIndex = 0
        }
    }

    private func configureLocked(sampleRate: Double) {
        guard self.configuredForRate != sampleRate else { return }
        self.configuredForRate = sampleRate

        let scale = sampleRate / 44100.0
        self.combBuffers = Self.combDelays.map { [Float](repeating: 0, count: max(Int(Double($0) * scale), 1)) }
        self.combIndex = [Int](repeating: 0, count: Self.combDelays.count)
        self.combFilterState = [Float](repeating: 0, count: Self.combDelays.count)
        self.allpassBuffers = Self.allpassDelays.map { [Float](repeating: 0, count: max(Int(Double($0) * scale), 1)) }
        self.allpassIndex = [Int](repeating: 0, count: Self.allpassDelays.count)
        let preDelayCount = max(Int(self.preDelayMS * Float(sampleRate) / 1000.0), 1)
        self.preDelayBuffer = [Float](repeating: 0, count: preDelayCount)
        self.preDelayIndex = 0
    }

    public func process(_ samples: inout [Float], sampleRate: Double) {
        guard !samples.isEmpty else { return }
        let (enabled, roomSize, damping, wet, dry) = self.queue.sync {
            (self.enabled, self.roomSize, self.damping, self.wetLevel, self.dryLevel)
        }
        guard enabled >= 0.5 else { return }

        self.queue.sync {
            self.configureLocked(sampleRate: sampleRate)

            // Room size sets the comb feedback: 0.7 is a small room, 0.9 a hall. Damping is a
            // one-pole lowpass in the feedback path, which is what makes the tail get darker as it
            // decays the way a real room does.
            let feedback = 0.7 + 0.2 * roomSize
            let dampCoef = 1.0 - 0.4 * damping
            let preDelayCount = self.preDelayBuffer.count
            let wetGain = wet * 0.5
            let dryGain = dry

            for i in 0 ..< samples.count {
                let input = samples[i]

                // Pre-delay: the direct-path gap that makes a room sound like it has walls.
                let delayed: Float
                if preDelayCount > 0 {
                    delayed = self.preDelayBuffer[self.preDelayIndex]
                    self.preDelayBuffer[self.preDelayIndex] = input
                    self.preDelayIndex = (self.preDelayIndex + 1) % preDelayCount
                } else {
                    delayed = input
                }

                var wetSignal: Float = 0
                for c in 0 ..< self.combBuffers.count {
                    let buffer = &self.combBuffers[c]
                    let index = self.combIndex[c]
                    let output = buffer[index]
                    // Damp the feedback so high frequencies decay faster.
                    self.combFilterState[c] = output * (1 - dampCoef) + self.combFilterState[c] * dampCoef
                    buffer[index] = delayed + self.combFilterState[c] * feedback
                    self.combIndex[c] = (index + 1) % buffer.count
                    wetSignal += output
                }
                wetSignal /= Float(self.combBuffers.count)

                for a in 0 ..< self.allpassBuffers.count {
                    let buffer = &self.allpassBuffers[a]
                    let index = self.allpassIndex[a]
                    let bufferOutput = buffer[index]
                    // Allpass: keeps the magnitude flat while scattering the phase, which is what
                    // turns a metallic comb ring into a diffuse tail.
                    let inputToAllpass = wetSignal
                    buffer[index] = inputToAllpass + bufferOutput * 0.5
                    wetSignal = bufferOutput - inputToAllpass * 0.5
                    self.allpassIndex[a] = (index + 1) % buffer.count
                }

                samples[i] = input * dryGain + wetSignal * wetGain
            }
        }
    }
}
