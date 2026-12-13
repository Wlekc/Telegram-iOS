import Foundation

/// What kind of ONNX graph a character-voice model file is, decided from its
/// declared inputs alone (no inference runs for detection).
///
/// - `waveform`: the whole pipeline in one graph — waveform in, waveform out
///   (the format our converter exports; input named audio/input/...).
/// - `synthesizer`: a bare RVC SynthesizerTrn export — content features and
///   pitch in, waveform out. It cannot run alone: the app must supply HuBERT
///   features, f0 and noise. `featureDim` is the phone embedding width from
///   the graph's declared shape (768 for v2, 256 for v1; 0 when dynamic).
/// - `unsupported`: neither shape; carries the declared input names so the
///   user-facing error can say exactly what the file is.
public enum VoiceGraphFormat: Equatable {
    case waveform
    case synthesizer(featureDim: Int, hasPitch: Bool, hasPitchf: Bool)
    case unsupported(inputs: [String])

    private static let waveformInputNames: Set<String> = ["audio", "input", "audio_input", "waveform", "x"]

    public static func detect(inputNames: [String], inputShapes: [[Int]]) -> VoiceGraphFormat {
        if inputNames.contains(where: { Self.waveformInputNames.contains($0) }) {
            return .waveform
        }
        if let phoneIndex = inputNames.firstIndex(of: "phone") {
            var featureDim = 0
            if inputShapes.indices.contains(phoneIndex), inputShapes[phoneIndex].count >= 3 {
                let declared = inputShapes[phoneIndex][2]
                if declared > 0 {
                    featureDim = declared
                }
            }
            return .synthesizer(
                featureDim: featureDim,
                hasPitch: inputNames.contains("pitch"),
                hasPitchf: inputNames.contains("pitchf")
            )
        }
        return .unsupported(inputs: inputNames)
    }

    /// Whether this format can be driven by the recording pipeline at all.
    /// A synthesizer without pitch inputs cannot be fed honestly.
    public var isSupported: Bool {
        switch self {
        case .waveform:
            return true
        case let .synthesizer(_, hasPitch, hasPitchf):
            return hasPitch && hasPitchf
        case .unsupported:
            return false
        }
    }
}
