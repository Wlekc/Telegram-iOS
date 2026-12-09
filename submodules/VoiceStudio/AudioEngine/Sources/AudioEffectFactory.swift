import Foundation

/// Builds an `AudioEffectChain` from a persisted specification.
///
/// A profile stores its chain as a plain array of `[String: Float]` dictionaries — identifier
/// first, parameters second — because that survives a schema change: an unknown effect identifier
/// is skipped rather than failing the load, and an unknown parameter is ignored by the effect
/// itself. A profile saved by a newer build therefore still opens on an older one, degraded rather
/// than broken.
public enum AudioEffectFactory {

    /// A chain specification as stored in a profile.
    public struct ChainSpec: Equatable, Codable {
        public var effects: [EffectSpec]

        public init(effects: [EffectSpec] = []) {
            self.effects = effects
        }

        public init?(json: [String: Any]) {
            guard let raw = json["effects"] as? [[String: Any]] else { return nil }
            var effects: [EffectSpec] = []
            for entry in raw {
                guard let spec = EffectSpec(json: entry) else { continue }
                effects.append(spec)
            }
            self.effects = effects
        }

        public var jsonObject: [String: Any] {
            return ["effects": self.effects.map { $0.jsonObject }]
        }
    }

    public struct EffectSpec: Equatable, Codable {
        public var identifier: String
        public var parameters: [String: Float]

        public init(identifier: String, parameters: [String: Float] = [:]) {
            self.identifier = identifier
            self.parameters = parameters
        }

        public init?(json: [String: Any]) {
            guard let identifier = json["id"] as? String else { return nil }
            self.identifier = identifier
            var parameters: [String: Float] = [:]
            if let raw = json["params"] as? [String: Any] {
                for (key, value) in raw {
                    if let number = value as? NSNumber {
                        parameters[key] = number.floatValue
                    }
                }
            }
            self.parameters = parameters
        }

        public var jsonObject: [String: Any] {
            var params: [String: Any] = [:]
            for (key, value) in self.parameters {
                params[key] = value
            }
            return ["id": self.identifier, "params": params]
        }

        public static func == (lhs: EffectSpec, rhs: EffectSpec) -> Bool {
            return lhs.identifier == rhs.identifier && lhs.parameters == rhs.parameters
        }
    }

    /// Every effect identifier this build understands, in the order the UI lists them.
    public static let availableIdentifiers: [String] = [
        "noiseReduction",
        "equalizer",
        "compressor",
        "clarity",
        "autoGain",
        "pitchShift",
        "character",
        "reverb",
        "speed",
        "silenceTrim",
    ]

    /// Construct the concrete effect for an identifier, or nil when the build does not know it.
    public static func makeEffect(identifier: String) -> AudioEffect? {
        switch identifier {
        case "noiseReduction": return NoiseReductionEffect()
        case "equalizer": return EqualizerEffect()
        case "compressor": return CompressorEffect()
        case "clarity": return ClarityEffect()
        case "autoGain": return AutoGainEffect()
        case "pitchShift": return PitchShiftEffect()
        case "character": return CharacterEffect()
        case "reverb": return ReverbEffect()
        case "speed": return SpeedEffect()
        case "silenceTrim": return SilenceTrimEffect()
        default: return nil
        }
    }

    /// Build a live chain from a spec, skipping anything this build cannot construct.
    public static func makeChain(spec: ChainSpec) -> AudioEffectChain {
        var effects: [AudioEffect] = []
        for effectSpec in spec.effects {
            guard let effect = self.makeEffect(identifier: effectSpec.identifier) else { continue }
            for (key, value) in effectSpec.parameters {
                effect.setParameter(identifier: key, value: value)
            }
            effects.append(effect)
        }
        return AudioEffectChain(effects: effects)
    }

    /// Capture a live chain back into a spec, for saving a profile.
    public static func spec(for chain: AudioEffectChain) -> ChainSpec {
        var effects: [EffectSpec] = []
        for effect in chain.effects {
            var parameters: [String: Float] = [:]
            for parameter in effect.parameters {
                parameters[parameter.identifier] = parameter.value
            }
            effects.append(EffectSpec(identifier: effect.identifier, parameters: parameters))
        }
        return ChainSpec(effects: effects)
    }

    // MARK: - Presets

    public enum Preset: String, CaseIterable {
        case natural
        case podcast
        case radio
        case deep
        case bright
        case clean

        public var displayName: String {
            switch self {
            case .natural: return "Natural"
            case .podcast: return "Podcast"
            case .radio: return "Radio"
            case .deep: return "Deep"
            case .bright: return "Bright"
            case .clean: return "Clean"
            }
        }

        public var spec: ChainSpec {
            switch self {
            case .natural:
                return ChainSpec(effects: [
                    EffectSpec(identifier: "noiseReduction", parameters: ["enabled": 1, "reduction": 0.5, "gateThreshold": -52]),
                    EffectSpec(identifier: "autoGain", parameters: ["enabled": 1, "target": -20]),
                ])
            case .podcast:
                return ChainSpec(effects: [
                    EffectSpec(identifier: "noiseReduction", parameters: ["enabled": 1, "reduction": 0.7, "gateThreshold": -50]),
                    EffectSpec(identifier: "equalizer", parameters: ["enabled": 1, "band1_gain": -3, "band3_gain": 3, "band4_gain": 2]),
                    EffectSpec(identifier: "compressor", parameters: ["enabled": 1, "threshold": -20, "ratio": 4, "makeup": 3]),
                    EffectSpec(identifier: "clarity", parameters: ["enabled": 1, "amount": 0.5]),
                    EffectSpec(identifier: "autoGain", parameters: ["enabled": 1, "target": -18]),
                ])
            case .radio:
                return ChainSpec(effects: [
                    EffectSpec(identifier: "noiseReduction", parameters: ["enabled": 1, "reduction": 0.8, "gateThreshold": -48]),
                    EffectSpec(identifier: "equalizer", parameters: ["enabled": 1, "band0_gain": 6, "band1_gain": -6, "band3_gain": 4, "band4_gain": -6]),
                    EffectSpec(identifier: "compressor", parameters: ["enabled": 1, "threshold": -24, "ratio": 8, "knee": 3, "makeup": 6]),
                    EffectSpec(identifier: "clarity", parameters: ["enabled": 1, "amount": 0.7]),
                    EffectSpec(identifier: "autoGain", parameters: ["enabled": 1, "target": -16, "maxGain": 30]),
                ])
            case .deep:
                return ChainSpec(effects: [
                    EffectSpec(identifier: "noiseReduction", parameters: ["enabled": 1, "reduction": 0.6]),
                    EffectSpec(identifier: "pitchShift", parameters: ["enabled": 1, "pitch": 0.82, "formant": 0.9]),
                    EffectSpec(identifier: "equalizer", parameters: ["enabled": 1, "band1_gain": 4, "band4_gain": -3]),
                    EffectSpec(identifier: "compressor", parameters: ["enabled": 1, "threshold": -20, "ratio": 4]),
                    EffectSpec(identifier: "autoGain", parameters: ["enabled": 1, "target": -20]),
                ])
            case .bright:
                return ChainSpec(effects: [
                    EffectSpec(identifier: "noiseReduction", parameters: ["enabled": 1, "reduction": 0.6]),
                    EffectSpec(identifier: "pitchShift", parameters: ["enabled": 1, "pitch": 1.15, "formant": 1.1]),
                    EffectSpec(identifier: "equalizer", parameters: ["enabled": 1, "band3_gain": 4, "band4_gain": 3]),
                    EffectSpec(identifier: "clarity", parameters: ["enabled": 1, "amount": 0.6]),
                    EffectSpec(identifier: "autoGain", parameters: ["enabled": 1, "target": -19]),
                ])
            case .clean:
                return ChainSpec(effects: [
                    EffectSpec(identifier: "noiseReduction", parameters: ["enabled": 1, "reduction": 0.85, "gateThreshold": -46, "floor": 0.08]),
                    EffectSpec(identifier: "equalizer", parameters: ["enabled": 1]),
                    EffectSpec(identifier: "compressor", parameters: ["enabled": 1, "threshold": -18, "ratio": 3]),
                    EffectSpec(identifier: "autoGain", parameters: ["enabled": 1, "target": -20]),
                    EffectSpec(identifier: "silenceTrim", parameters: ["enabled": 1, "minimumGap": 900]),
                ])
            }
        }
    }
}
