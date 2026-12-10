import Foundation
import AVFoundation
import Accelerate

/// A single audio effect in a chain.
///
/// Effects are stateless with respect to the buffer they are given: `process` may be called on
/// successive chunks of one continuous recording, and must carry its own filter state across those
/// calls (that is what `reset()` is for — call it when a new recording starts, never between the
/// chunks of one).
public protocol AudioEffect: AnyObject {
    /// Stable identifier, used to look the effect up in a persisted chain and to match a saved
    /// parameter set against the effect that is actually installed.
    var identifier: String { get }

    /// Human-readable name. Localisation is the UI's job; this is the developer-facing fallback and
    /// what a preset file stores when it has no localized string.
    var displayName: String { get }

    /// Parameters the user can drive, in the order the UI should present them.
    var parameters: [AudioEffectParameter] { get }

    /// Whether this effect is cheap enough for the REAL-TIME mode. Effects that need a whole
    /// recording (silence removal, which changes duration) return `false`.
    var supportsRealtime: Bool { get }

    /// Whether processing changes the number of samples. Only silence removal does; everything that
    /// does has `changesDuration == true` and cannot run in a streaming pipeline.
    var changesDuration: Bool { get }

    /// Set a parameter by identifier. Unknown identifiers are ignored (a preset saved by a newer
    /// build must not crash an older one).
    func setParameter(identifier: String, value: Float)

    /// Current value of a parameter, or nil when unknown.
    func parameterValue(identifier: String) -> Float?

    /// Process one chunk of mono, non-interleaved float samples in place.
    ///
    /// - Parameter samples: `channelCount == 1`, `format == .float32`, non-interleaved. The engine
    ///   downmixes before calling and upmixes after, so effects never see interleaved data.
    func process(_ samples: inout [Float], sampleRate: Double)

    /// Drop all filter/history state. Call at the start of a new recording.
    func reset()
}

public extension AudioEffect {
    var supportsRealtime: Bool { true }
    var changesDuration: Bool { false }

    func parameterValue(identifier: String) -> Float? {
        return self.parameters.first(where: { $0.identifier == identifier })?.value
    }
}

/// One user-facing knob on an effect.
public struct AudioEffectParameter: Equatable {
    public let identifier: String
    public let displayName: String
    public let range: ClosedRange<Float>
    public let value: Float
    /// Unit suffix for display: "dB", "Hz", "%", "ms". Empty when the value is shown bare.
    public let unit: String

    public init(identifier: String, displayName: String, range: ClosedRange<Float>, value: Float, unit: String = "") {
        self.identifier = identifier
        self.displayName = displayName
        self.range = range
        self.value = min(max(value, range.lowerBound), range.upperBound)
        self.unit = unit
    }
}

/// A serial effect chain: input goes through effect 0, then 1, then …
///
/// The chain owns its effects and is the only thing that mutates them, so a chain can be snapshotted
/// into a `VoiceProfile` and restored without the profile knowing anything about DSP.
public final class AudioEffectChain: @unchecked Sendable {
    private let queue = DispatchQueue(label: "VoiceStudio.AudioEffectChain")
    private var _effects: [AudioEffect] = []

    public init(effects: [AudioEffect] = []) {
        self._effects = effects
    }

    public var effects: [AudioEffect] {
        return self.queue.sync { self._effects }
    }

    public var isEmpty: Bool {
        return self.queue.sync { self._effects.isEmpty }
    }

    public func append(_ effect: AudioEffect) {
        self.queue.sync {
            self._effects.append(effect)
        }
    }

    public func remove(at index: Int) {
        self.queue.sync {
            if index >= 0 && index < self._effects.count {
                self._effects.remove(at: index)
            }
        }
    }

    public func move(from: Int, to: Int) {
        self.queue.sync {
            guard from >= 0, from < self._effects.count, to >= 0, to < self._effects.count else {
                return
            }
            let effect = self._effects.remove(at: from)
            self._effects.insert(effect, at: to)
        }
    }

    /// Clear every effect's state without changing the chain's composition.
    public func reset() {
        self.queue.sync {
            for effect in self._effects {
                effect.reset()
            }
        }
    }

    /// Run one chunk through every effect in order.
    public func process(_ samples: inout [Float], sampleRate: Double) {
        let effects = self.queue.sync { self._effects }
        for effect in effects {
            effect.process(&samples, sampleRate: sampleRate)
        }
    }

    /// Whether the whole chain can run in REAL-TIME mode.
    public var supportsRealtime: Bool {
        return self.queue.sync { self._effects.allSatisfy { $0.supportsRealtime && !$0.changesDuration } }
    }

    /// Total latency the chain adds, in samples, at the given rate. Effects that need a look-ahead
    /// window report it; this is what the REAL-TIME budget is measured against.
    public func latencySamples(sampleRate: Double) -> Int {
        let effects = self.queue.sync { self._effects }
        return effects.reduce(0) { partial, effect in
            return partial + ((effect as? LatencyReportingEffect)?.latencySamples(sampleRate: sampleRate) ?? 0)
        }
    }
}

/// Implemented by effects that introduce a known delay (a look-ahead compressor, a phase vocoder
/// window). The engine compensates for it so the output stays aligned with the input.
public protocol LatencyReportingEffect: AudioEffect {
    func latencySamples(sampleRate: Double) -> Int
}
