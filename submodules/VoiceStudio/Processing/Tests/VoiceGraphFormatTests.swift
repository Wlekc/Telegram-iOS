import XCTest
@testable import VoiceStudioProcessing

final class VoiceGraphFormatTests: XCTestCase {
    func testWaveformGraphByKnownNames() {
        for name in ["audio", "input", "audio_input", "waveform", "x"] {
            XCTAssertEqual(VoiceGraphFormat.detect(inputNames: [name], inputShapes: [[1, -1]]), .waveform, name)
        }
    }

    func testSynthesizerV2() {
        let format = VoiceGraphFormat.detect(
            inputNames: ["phone", "phone_lengths", "pitch", "pitchf", "ds", "rnd"],
            inputShapes: [[1, -1, 768], [1], [1, -1], [1, -1], [1], [1, 192, -1]]
        )
        XCTAssertEqual(format, .synthesizer(featureDim: 768, staticFrames: 0, hasPitch: true, hasPitchf: true))
        XCTAssertTrue(format.isSupported)
    }

    func testSynthesizerV1() {
        let format = VoiceGraphFormat.detect(
            inputNames: ["phone", "phone_lengths", "pitch", "pitchf", "ds"],
            inputShapes: [[1, -1, 256], [1], [1, -1], [1, -1], [1]]
        )
        XCTAssertEqual(format, .synthesizer(featureDim: 256, staticFrames: 0, hasPitch: true, hasPitchf: true))
    }

    func testSynthesizerStaticFramesFromShape() {
        let format = VoiceGraphFormat.detect(
            inputNames: ["phone", "phone_lengths", "pitch", "pitchf", "ds", "rnd"],
            inputShapes: [[1, 178, 768], [1], [1, 178], [1, 178], [1], [1, 192, 178]]
        )
        XCTAssertEqual(format, .synthesizer(featureDim: 768, staticFrames: 178, hasPitch: true, hasPitchf: true))
    }

    func testSynthesizerWithoutPitchIsUnsupported() {
        let noPitchf = VoiceGraphFormat.detect(
            inputNames: ["phone", "pitch", "ds"],
            inputShapes: [[1, -1, 768], [1, -1], [1]]
        )
        XCTAssertEqual(noPitchf, .synthesizer(featureDim: 768, staticFrames: 0, hasPitch: true, hasPitchf: false))
        XCTAssertFalse(noPitchf.isSupported)

        let noPitch = VoiceGraphFormat.detect(
            inputNames: ["phone", "pitchf", "ds"],
            inputShapes: [[1, -1, 768], [1, -1], [1]]
        )
        XCTAssertFalse(noPitch.isSupported)
    }

    func testDynamicFeatureDimIsZero() {
        let format = VoiceGraphFormat.detect(
            inputNames: ["phone", "pitch", "pitchf"],
            inputShapes: [[1, -1, -1], [1, -1], [1, -1]]
        )
        XCTAssertEqual(format, .synthesizer(featureDim: 0, staticFrames: 0, hasPitch: true, hasPitchf: true))
    }

    func testUnknownGraphListsInputs() {
        let format = VoiceGraphFormat.detect(inputNames: ["mel", "speaker"], inputShapes: [[1, 80, -1], [1]])
        XCTAssertEqual(format, .unsupported(inputs: ["mel", "speaker"]))
        XCTAssertFalse(format.isSupported)
    }
}
