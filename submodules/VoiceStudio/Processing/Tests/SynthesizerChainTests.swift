import XCTest
@testable import VoiceStudioProcessing

final class SynthesizerChainTests: XCTestCase {
    func testPitchCoarseRangeAndUnvoiced() {
        let (hz, coarse) = RvcPitch.convert(f0: [0, 50, 220, 440, 1100, 2000], transposeSemitones: 0)
        XCTAssertEqual(hz, [0, 50, 220, 440, 1100, 2000])
        XCTAssertEqual(coarse[0], 1)
        XCTAssertEqual(coarse[1], 1)
        XCTAssertEqual(coarse[5], 255)
        XCTAssertTrue(coarse[2] > 0 && coarse[2] < coarse[3] && coarse[3] < 255)
        for value in coarse {
            XCTAssertTrue(value >= 1 && value <= 255)
        }
    }

    func testPitchTransposeDoublesFrequency() {
        let (hz, coarse) = RvcPitch.convert(f0: [220], transposeSemitones: 12)
        XCTAssertEqual(hz.first ?? 0, 440, accuracy: 0.001)
        let (_, baseCoarse) = RvcPitch.convert(f0: [220], transposeSemitones: 0)
        XCTAssertGreaterThan(coarse[0], baseCoarse[0])
    }

    func testSynthesizerInputsShapesAreConsistent() {
        let featureFrames = 10
        let dim = 768
        let features = [Float](repeating: 0.25, count: featureFrames * dim)
        let f0 = [Float](repeating: 200, count: 20)
        let coarse = [Int64](repeating: 100, count: 20)
        guard let inputs = SynthesizerInputs(features: features, featureFrames: featureFrames, featureDim: dim, f0Hz: f0, coarse: coarse, seed: 42) else {
            XCTFail("inputs must build")
            return
        }
        XCTAssertEqual(inputs.frameCount, 20)
        XCTAssertEqual(inputs.phoneShape, [1, 20, 768])
        XCTAssertEqual(inputs.phone.count, 20 * 768)
        XCTAssertEqual(inputs.phoneLengths, [20])
        XCTAssertEqual(inputs.pitch.count, 20)
        XCTAssertEqual(inputs.pitchf.count, 20)
        XCTAssertEqual(inputs.speakerId, [0])
        XCTAssertEqual(inputs.noiseShape, [1, 192, 20])
        XCTAssertEqual(inputs.noise.count, 192 * 20)
        XCTAssertTrue(inputs.phone.allSatisfy { $0 == 0.25 })
    }

    func testSynthesizerInputsRejectInconsistentInput() {
        XCTAssertNil(SynthesizerInputs(features: [1, 2, 3], featureFrames: 2, featureDim: 2, f0Hz: [100], coarse: [10], seed: 1))
        XCTAssertNil(SynthesizerInputs(features: [1, 2], featureFrames: 1, featureDim: 2, f0Hz: [100, 110], coarse: [10], seed: 1))
        XCTAssertNil(SynthesizerInputs(features: [], featureFrames: 0, featureDim: 768, f0Hz: [100], coarse: [10], seed: 1))
    }

    func testSynthesizerInputsTargetFramesPadAndTrim() {
        let features = [Float](repeating: 0.5, count: 4 * 8)
        guard let padded = SynthesizerInputs(features: features, featureFrames: 4, featureDim: 8, f0Hz: [100, 110], coarse: [10, 11], targetFrames: 5, seed: 3) else {
            XCTFail("padded inputs must build")
            return
        }
        XCTAssertEqual(padded.frameCount, 5)
        XCTAssertEqual(padded.phoneShape, [1, 5, 8])
        XCTAssertEqual(padded.pitchf, [100, 110, 0, 0, 0])
        XCTAssertEqual(padded.pitch, [10, 11, 1, 1, 1])
        XCTAssertEqual(padded.noiseShape, [1, 192, 5])

        guard let trimmed = SynthesizerInputs(features: features, featureFrames: 4, featureDim: 8, f0Hz: [100, 110, 120, 130], coarse: [10, 11, 12, 13], targetFrames: 2, seed: 3) else {
            XCTFail("trimmed inputs must build")
            return
        }
        XCTAssertEqual(trimmed.frameCount, 2)
        XCTAssertEqual(trimmed.pitchf, [100, 110])
    }

    func testOddWindowStartKeepsFeaturesAndPitchAligned() throws {
        let inputs = try XCTUnwrap(SynthesizerInputs(features: [1, 2, 3], featureFrames: 3, featureDim: 1,
            f0Hz: [100, 110, 120, 130, 140, 150], coarse: [10, 11, 12, 13, 14, 15], targetFrames: 5, offset: 3, seed: 1))
        XCTAssertEqual(inputs.phone, [2, 3, 3, 0, 0])
        XCTAssertEqual(inputs.pitchf, [130, 140, 150, 0, 0])
        XCTAssertEqual(inputs.pitch, [13, 14, 15, 1, 1])
    }

    func testFixedWindowsPreserveTimelineThroughLastSample() throws {
        for total in [37, 100, 101, 500, 3000] {
            let audio = try XCTUnwrap(SynthesizerInputs.render(totalFrames: total, window: 100, samplesPerFrame: 2) { offset in
                return (0 ..< 200).map { Float(offset * 2 + $0 + 1) }
            })
            XCTAssertEqual(audio.count, total * 2)
            for i in audio.indices {
                XCTAssertEqual(audio[i], Float(i + 1), accuracy: 0.001)
            }
        }
    }

    func testFailedOrShortWindowDiscardsEarlierAudio() {
        for bad in [[], [Float](repeating: 0, count: 99), [Float](repeating: .nan, count: 100)] {
            XCTAssertNil(SynthesizerInputs.render(totalFrames: 500, window: 100, samplesPerFrame: 1) { offset in
                return offset == 0 ? [Float](repeating: 1, count: 100) : bad
            })
        }
    }

    func testGaussianNoiseIsSeededAndStandardNormal() {
        let first = SynthesizerInputs.gaussianNoise(count: 10_000, seed: 7)
        let second = SynthesizerInputs.gaussianNoise(count: 10_000, seed: 7)
        XCTAssertEqual(first, second)
        let other = SynthesizerInputs.gaussianNoise(count: 10_000, seed: 8)
        XCTAssertNotEqual(first, other)
        let mean = first.reduce(0.0) { $0 + Double($1) } / Double(first.count)
        let variance = first.reduce(0.0) { $0 + pow(Double($1) - mean, 2) } / Double(first.count)
        XCTAssertEqual(mean, 0, accuracy: 0.05)
        XCTAssertEqual(sqrt(variance), 1, accuracy: 0.05)
        XCTAssertTrue(first.allSatisfy { $0.isFinite })
    }
}
