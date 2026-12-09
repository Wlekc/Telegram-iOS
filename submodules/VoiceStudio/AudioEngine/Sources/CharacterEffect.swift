import Foundation
import Accelerate

/// Character effects: Robot, Cartoon, Spatial.
///
/// These are the "fun" presets, and they are built from the same primitives as the serious effects
/// rather than being special cases — Robot is a carrier-modulated ring modulator, Cartoon is a
/// pitch envelope, Spatial is an Haas-style stereo widener run on the mono signal by way of a short
/// comb. Keeping them in the same framework means a profile can mix a character effect with the
/// normal chain, which is what makes presets interesting.
public final class CharacterEffect: AudioEffect {
    public enum Kind: String, CaseIterable {
        case robot
        case cartoon
        case spatial
    }

    public let identifier = "character"
    public let displayName = "Character"

    private let queue = DispatchQueue(label: "VoiceStudio.CharacterEffect")

    private var kind: Kind = .robot
    private var amount: Float = 0.5
    private var enabled: Float = 0

    // Robot: carrier frequency of the ring modulator and its mix.
    private var carrierHz: Float = 60

    // Cartoon: how far the pitch envelope sweeps, and how fast.
    private var cartoonDepth: Float = 0.6
    private var cartoonRateHz: Float = 4

    // Spatial: the Haas delay and the amount of cross-feed.
    private var spatialDelayMS: Float = 12
    private var spatialWidth: Float = 0.5

    private var phase: Float = 0
    private var lastRate: Double = 44100

    public init() {}

    public var parameters: [AudioEffectParameter] {
        return [
            AudioEffectParameter(identifier: "enabled", displayName: "Enabled", range: 0 ... 1, value: self.enabled),
            AudioEffectParameter(identifier: "kind", displayName: "Kind", range: 0 ... 2, value: Self.kindIndex(self.kind)),
            AudioEffectParameter(identifier: "amount", displayName: "Amount", range: 0 ... 1, value: self.amount),
            AudioEffectParameter(identifier: "carrier", displayName: "Carrier", range: 20 ... 400, value: self.carrierHz, unit: "Hz"),
            AudioEffectParameter(identifier: "cartoonDepth", displayName: "Cartoon depth", range: 0 ... 1, value: self.cartoonDepth),
            AudioEffectParameter(identifier: "cartoonRate", displayName: "Cartoon rate", range: 0.5 ... 20, value: self.cartoonRateHz, unit: "Hz"),
            AudioEffectParameter(identifier: "spatialDelay", displayName: "Spatial delay", range: 1 ... 60, value: self.spatialDelayMS, unit: "ms"),
            AudioEffectParameter(identifier: "spatialWidth", displayName: "Spatial width", range: 0 ... 1, value: self.spatialWidth),
        ]
    }

    private static func kindIndex(_ kind: Kind) -> Float {
        switch kind {
        case .robot: return 0
        case .cartoon: return 1
        case .spatial: return 2
        }
    }

    public func setParameter(identifier: String, value: Float) {
        self.queue.sync {
            switch identifier {
            case "enabled": self.enabled = value >= 0.5 ? 1 : 0
            case "kind":
                let index = Int(round(value))
                self.kind = Kind.allCases[max(0, min(index, Kind.allCases.count - 1))]
            case "amount": self.amount = min(max(value, 0), 1)
            case "carrier": self.carrierHz = min(max(value, 10), 2000)
            case "cartoonDepth": self.cartoonDepth = min(max(value, 0), 1)
            case "cartoonRate": self.cartoonRateHz = min(max(value, 0.1), 50)
            case "spatialDelay": self.spatialDelayMS = min(max(value, 0), 100)
            case "spatialWidth": self.spatialWidth = min(max(value, 0), 1)
            default: break
            }
        }
    }

    public func reset() {
        self.queue.sync { self.phase = 0 }
    }

    public func process(_ samples: inout [Float], sampleRate: Double) {
        guard !samples.isEmpty else { return }
        let (enabled, kind, amount, carrier, cartoonDepth, cartoonRate, spatialDelayMS, spatialWidth) = self.queue.sync {
            (self.enabled, self.kind, self.amount, self.carrierHz, self.cartoonDepth, self.cartoonRateHz, self.spatialDelayMS, self.spatialWidth)
        }
        guard enabled >= 0.5, amount > 0.001 else { return }
        self.lastRate = sampleRate

        switch kind {
        case .robot:
            // Ring modulation: multiply by a carrier. A pure ring modulator produces the classic
            // metallic robotic tone because it shifts every harmonic by the carrier frequency,
            // destroying the harmonic relationship the ear uses to recognise a voice.
            let phaseStep = Float(2.0 * Double.pi * Double(carrier) / sampleRate)
            let mix = amount
            var phase = self.queue.sync { self.phase }
            for i in 0 ..< samples.count {
                let carrier_ = sin(phase)
                // Blend between the original and the modulated signal so 0.5 is half-robot rather
                // than a different effect entirely.
                samples[i] = samples[i] * (1 - mix) + samples[i] * carrier_ * mix
                phase += phaseStep
                if phase > Float(2.0 * Double.pi) {
                    phase -= Float(2.0 * Double.pi)
                }
            }
            self.queue.sync { self.phase = phase }

        case .cartoon:
            // A pitch envelope: resample the signal by a slowly-varying ratio. A sine LFO gives
            // the classic "wobble"; depth 0 leaves the voice alone, depth 1 sweeps a full octave.
            var lfoPhase: Float = 0
            let lfoStep = Float(2.0 * Double.pi * Double(cartoonRate) / sampleRate)
            let maxRatio = 1.0 + cartoonDepth
            let minRatio = 1.0 / maxRatio
            var output = [Float]()
            output.reserveCapacity(samples.count)
            var readPosition: Float = 0
            while Int(readPosition) < samples.count {
                let lfo = sin(lfoPhase)
                // Map the LFO onto the ratio range, geometrically so the sweep sounds even.
                let centre = sqrt(maxRatio * minRatio)
                let half = sqrt(maxRatio / minRatio)
                let ratio = centre * pow(half, lfo * amount)
                let index = Int(readPosition)
                if index + 1 < samples.count {
                    let fraction = readPosition - Float(index)
                    output.append(samples[index] * (1 - fraction) + samples[index + 1] * fraction)
                } else if index < samples.count {
                    output.append(samples[index])
                }
                readPosition += ratio
                lfoPhase += lfoStep
                if lfoPhase > Float(2.0 * Double.pi) {
                    lfoPhase -= Float(2.0 * Double.pi)
                }
            }
            samples = output

        case .spatial:
            // Haas widening on a mono source: feed a delayed copy back in. Because the input is
            // mono this is really a comb, which adds a sense of space rather than true stereo
            // width — but a voice message is mono, so true stereo width is not on offer anyway.
            let delaySamples = Int(spatialDelayMS * Float(sampleRate) / 1000.0)
            guard delaySamples > 0, samples.count > delaySamples else { return }
            var delayBuffer = [Float](repeating: 0, count: delaySamples)
            var delayIndex = 0
            let width = spatialWidth * amount
            for i in 0 ..< samples.count {
                let delayed = delayBuffer[delayIndex]
                delayBuffer[delayIndex] = samples[i]
                delayIndex = (delayIndex + 1) % delaySamples
                samples[i] = samples[i] + delayed * width
            }
        }
    }
}
