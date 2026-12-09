import Foundation
import Accelerate

/// Multi-band equalizer built from cascaded biquads.
///
/// The bands are fixed at the frequencies that matter for speech: a high-pass against handling
/// noise and DC, low/mid/high shelves for body, presence and air, plus two peaking bands that can
/// be aimed at a specific problem (a room mode, sibilance around 6–8 kHz).
public final class EqualizerEffect: AudioEffect {
    public let identifier = "equalizer"
    public let displayName = "Equalizer"

    public struct Band {
        public let kind: BiquadKind
        public let defaultFrequency: Float
        public let defaultGainDB: Float
        public let label: String
        let filter = BiquadFilter()
        var frequency: Float
        var gainDB: Float
        var q: Float

        init(kind: BiquadKind, frequency: Float, gainDB: Float, label: String, q: Float = 1.0) {
            self.kind = kind
            self.defaultFrequency = frequency
            self.defaultGainDB = gainDB
            self.label = label
            self.frequency = frequency
            self.gainDB = gainDB
            self.q = q
        }
    }

    private let queue = DispatchQueue(label: "VoiceStudio.EqualizerEffect")
    private var bands: [Band]
    private var enabled: Float = 1

    public init() {
        // Frequencies chosen for the voice band (roughly 80 Hz – 8 kHz) rather than for music:
        // below 80 Hz there is only rumble, above 10 kHz only hiss in a phone recording.
        self.bands = [
            Band(kind: .highPass, frequency: 80, gainDB: 0, label: "Rumble", q: 0.7071),
            Band(kind: .lowShelf, frequency: 200, gainDB: 0, label: "Body"),
            Band(kind: .peaking, frequency: 500, gainDB: 0, label: "Warmth", q: 1.0),
            Band(kind: .peaking, frequency: 3000, gainDB: 0, label: "Presence", q: 1.0),
            Band(kind: .highShelf, frequency: 7000, gainDB: 0, label: "Air"),
        ]
    }

    public var parameters: [AudioEffectParameter] {
        return self.queue.sync {
            var result: [AudioEffectParameter] = [
                AudioEffectParameter(identifier: "enabled", displayName: "Enabled", range: 0 ... 1, value: self.enabled)
            ]
            for (index, band) in self.bands.enumerated() {
                let prefix = "band\(index)"
                result.append(AudioEffectParameter(
                    identifier: prefix + "_gain",
                    displayName: band.label + " gain",
                    range: -12 ... 12,
                    value: band.gainDB,
                    unit: "dB"
                ))
                // The high-pass has no meaningful gain of its own: its job is fixed.
                if band.kind != .highPass {
                    result.append(AudioEffectParameter(
                        identifier: prefix + "_freq",
                        displayName: band.label + " frequency",
                        range: band.kind == .highShelf ? 4000 ... 14000 : 60 ... 8000,
                        value: band.frequency,
                        unit: "Hz"
                    ))
                }
            }
            return result
        }
    }

    public func setParameter(identifier: String, value: Float) {
        self.queue.sync {
            if identifier == "enabled" {
                self.enabled = value >= 0.5 ? 1 : 0
                return
            }
            guard identifier.hasPrefix("band") else { return }
            let rest = identifier.dropFirst(4)
            guard let underscore = rest.firstIndex(of: "_") else { return }
            guard let index = Int(rest[..<underscore]) else { return }
            guard index >= 0 && index < self.bands.count else { return }
            let key = String(rest[rest.index(after: underscore)...])

            if key == "gain" {
                self.bands[index].gainDB = value
                self.redesignLocked(index: index)
            } else if key == "freq" {
                self.bands[index].frequency = value
                self.redesignLocked(index: index)
            }
        }
    }

    public func reset() {
        self.queue.sync {
            for i in 0 ..< self.bands.count {
                self.bands[i].filter.reset()
            }
        }
    }

    private func redesignLocked(index: Int) {
        let band = self.bands[index]
        // The high-pass is a fixed 12 dB/oct rumble filter; the parameter only arms it.
        if band.kind == .highPass {
            band.filter.design(.highPass, frequency: 80, sampleRate: self.lastSampleRate, q: 0.7071)
        } else {
            band.filter.design(band.kind, frequency: band.frequency, sampleRate: self.lastSampleRate, q: band.q, gainDB: band.gainDB)
        }
    }

    // The sample rate is not known until the first buffer arrives, so the bands are designed lazily.
    private var lastSampleRate: Double = 44100
    private var designedForRate: Double = 0

    public func process(_ samples: inout [Float], sampleRate: Double) {
        guard !samples.isEmpty else { return }
        self.queue.sync {
            if self.designedForRate != sampleRate {
                self.lastSampleRate = sampleRate
                self.designedForRate = sampleRate
                for i in 0 ..< self.bands.count {
                    self.redesignLocked(index: i)
                }
            }
            guard self.enabled >= 0.5 else { return }
            for band in self.bands {
                band.filter.process(&samples)
            }
        }
    }

    /// Overall gain change at `frequency`, in dB — for the UI's response curve.
    public func responseDB(at frequency: Float, sampleRate: Double) -> Float {
        return self.queue.sync {
            guard self.enabled >= 0.5 else { return 0 }
            return self.bands.reduce(0) { $0 + $1.filter.magnitudeDB(at: frequency, sampleRate: sampleRate) }
        }
    }

    /// Peak of the magnitude response over the audible band, used by the tests to assert that a
    /// boosted band really boosts and a cut really cuts.
    public func extremeResponseDB(sampleRate: Double) -> (min: Float, max: Float) {
        var minDB: Float = 0
        var maxDB: Float = 0
        var frequency: Float = 40
        while frequency <= 16000 {
            let db = self.responseDB(at: frequency, sampleRate: sampleRate)
            minDB = min(minDB, db)
            maxDB = max(maxDB, db)
            frequency *= 1.05
        }
        return (minDB, maxDB)
    }
}
