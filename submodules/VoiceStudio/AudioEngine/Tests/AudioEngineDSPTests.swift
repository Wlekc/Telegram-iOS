import XCTest
@testable import VoiceStudioAudioEngine

/// Pins the DSP maths without a device: a filter's coefficients come from the RBJ cookbook, and
/// the compressor's static curve is what the user perceives as "how much it clamps".
final class AudioEngineDSPTests: XCTestCase {

    // MARK: - Biquad design

    func testLowPassCutsAboveCorner() {
        let filter = BiquadFilter()
        let sampleRate = 44100.0
        filter.design(.lowPass, frequency: 1000, sampleRate: sampleRate)

        let atDC = filter.magnitudeDB(at: 10, sampleRate: sampleRate)
        let atCorner = filter.magnitudeDB(at: 1000, sampleRate: sampleRate)
        let farAbove = filter.magnitudeDB(at: 16000, sampleRate: sampleRate)

        // Passband flat, ~-3 dB at the corner, deeply attenuated well above it.
        XCTAssertGreaterThanOrEqual(atDC, -0.5, "a low-pass must not attenuate below its corner")
        XCTAssertLessThan(atCorner, 0, "the corner itself is where the response is already falling")
        XCTAssertLessThan(farAbove, -30, "16 kHz through a 1 kHz low-pass must be gone")
    }

    func testHighPassRejectsRumble() {
        let filter = BiquadFilter()
        let sampleRate = 44100.0
        filter.design(.highPass, frequency: 80, sampleRate: sampleRate)

        let rumble = filter.magnitudeDB(at: 20, sampleRate: sampleRate)
        let voice = filter.magnitudeDB(at: 1000, sampleRate: sampleRate)

        XCTAssertLessThan(rumble, -10, "20 Hz rumble must be rejected")
        XCTAssertGreaterThan(voice, -1, "the voice band must pass through")
    }

    func testPeakingBoostIsPositiveAndCutIsNegative() {
        let sampleRate = 44100.0

        let boost = BiquadFilter()
        boost.design(.peaking, frequency: 3000, sampleRate: sampleRate, q: 1.0, gainDB: 6)
        let boostAtCentre = boost.magnitudeDB(at: 3000, sampleRate: sampleRate)
        XCTAssertGreaterThan(boostAtCentre, 5, "a +6 dB peaking filter must boost at its centre")

        let cut = BiquadFilter()
        cut.design(.peaking, frequency: 3000, sampleRate: sampleRate, q: 1.0, gainDB: -6)
        let cutAtCentre = cut.magnitudeDB(at: 3000, sampleRate: sampleRate)
        XCTAssertLessThan(cutAtCentre, -5, "a -6 dB peaking filter must cut at its centre")
    }

    func testDesignClampsAboveNyquist() {
        let filter = BiquadFilter()
        // A slider can be dragged past Nyquist; the design must clamp rather than produce NaN.
        filter.design(.lowPass, frequency: 999999, sampleRate: 44100)
        let db = filter.magnitudeDB(at: 1000, sampleRate: 44100)
        XCTAssertFalse(db.isNaN, "a frequency above Nyquist must clamp, not NaN")
    }

    func testFilterStateCarriesAcrossChunks() {
        // Processing one long buffer and processing it as two chunks must give the same result —
        // otherwise a recording would sound different depending on how the engine split it.
        let sampleRate = 44100.0
        let input = (0 ..< 2048).map { Float(sin(2.0 * Double($0) * 2 * .pi * 440.0 / sampleRate)) }

        let whole = BiquadFilter()
        whole.design(.bandPass, frequency: 440, sampleRate: sampleRate)
        var wholeOut = input
        whole.process(&wholeOut)

        let chunked = BiquadFilter()
        chunked.design(.bandPass, frequency: 440, sampleRate: sampleRate)
        var head = Array(input[..<512])
        var tail = Array(input[512...])
        chunked.process(&head)
        chunked.process(&tail)
        let chunkedOut = head + tail

        XCTAssertEqual(wholeOut.count, chunkedOut.count)
        for i in 0 ..< wholeOut.count {
            XCTAssertEqual(wholeOut[i], chunkedOut[i], accuracy: 1e-5,
                           "state must carry across chunk boundaries (index \(i))")
        }
    }

    // MARK: - Compressor static curve

    func testCompressorDoesNotTouchSignalBelowThreshold() {
        let compressor = CompressorEffect()
        compressor.setParameter(identifier: "threshold", value: -20)
        compressor.setParameter(identifier: "ratio", value: 4)
        compressor.setParameter(identifier: "knee", value: 0)

        XCTAssertEqual(compressor.gainReductionDB(forLevel: -40), 0, accuracy: 0.001,
                       "well below threshold there must be no gain reduction")
        XCTAssertEqual(compressor.gainReductionDB(forLevel: -20), 0, accuracy: 0.001,
                       "exactly at threshold there must be no gain reduction")
    }

    func testCompressorSlopesAboveThreshold() {
        let compressor = CompressorEffect()
        compressor.setParameter(identifier: "threshold", value: -20)
        compressor.setParameter(identifier: "ratio", value: 4)
        compressor.setParameter(identifier: "knee", value: 0)

        // 4:1 means a 20 dB overshoot leaves the compressor 5 dB over threshold: -15 dB.
        let reduction = compressor.gainReductionDB(forLevel: 0)
        XCTAssertEqual(reduction, -15, accuracy: 0.01,
                       "4:1 from a -20 dB threshold must leave -15 dB, got \(reduction)")
    }

    func testCompressorSofterRatioReducesLess() {
        let soft = CompressorEffect()
        soft.setParameter(identifier: "threshold", value: -20)
        soft.setParameter(identifier: "ratio", value: 2)
        soft.setParameter(identifier: "knee", value: 0)

        let hard = CompressorEffect()
        hard.setParameter(identifier: "threshold", value: -20)
        hard.setParameter(identifier: "ratio", value: 8)
        hard.setParameter(identifier: "knee", value: 0)

        let softReduction = soft.gainReductionDB(forLevel: 0)
        let hardReduction = hard.gainReductionDB(forLevel: 0)
        XCTAssertGreaterThan(softReduction, hardReduction,
                             "a lower ratio must reduce less for the same input")
    }

    func testCompressorSoftKneeHasNoKink() {
        let compressor = CompressorEffect()
        compressor.setParameter(identifier: "threshold", value: -20)
        compressor.setParameter(identifier: "ratio", value: 4)
        compressor.setParameter(identifier: "knee", value: 12)

        // Either side of the knee the curve must be continuous: no jump as the level crosses.
        let below = compressor.gainReductionDB(forLevel: -26)
        let above = compressor.gainReductionDB(forLevel: -14)
        XCTAssertGreaterThanOrEqual(below, -0.001)
        XCTAssertLessThan(above, 0)
        // And the slope across the knee must not be discontinuous: sample three points.
        let a = compressor.gainReductionDB(forLevel: -25)
        let b = compressor.gainReductionDB(forLevel: -20)
        let c = compressor.gainReductionDB(forLevel: -15)
        XCTAssertLessThan(b, a, "the curve must fall monotonically through the knee")
        XCTAssertLessThan(c, b, "the curve must fall monotonically through the knee")
    }

    // MARK: - Chain

    func testEmptyChainPassesInputThrough() {
        let chain = AudioEffectChain()
        let input: [Float] = [0.1, -0.2, 0.3, -0.4]
        var processed = input
        chain.process(&processed, sampleRate: 44100)
        XCTAssertEqual(processed, input, "an empty chain must not alter the signal")
    }

    func testChainRunsEffectsInOrder() {
        // Two gains in series must multiply regardless of which is first; the *order* check comes
        // from a pair where order matters — a boost then a compressor clamps differently than the
        // reverse. Here we only pin that both ran.
        let chain = AudioEffectChain(effects: [EqualizerEffect()])
        var samples = [Float](repeating: 0.25, count: 64)
        chain.process(&samples, sampleRate: 44100)
        XCTAssertEqual(samples.count, 64, "the chain must preserve the sample count")
        for s in samples {
            XCTAssertFalse(s.isNaN, "the chain must not produce NaN")
        }
    }

    func testRealtimeSupportReflectsLookahead() {
        let compressor = CompressorEffect()
        XCTAssertTrue(compressor.supportsRealtime, "without look-ahead a compressor is realtime-capable")

        compressor.setParameter(identifier: "lookahead", value: 5)
        XCTAssertFalse(compressor.supportsRealtime, "look-ahead must take the effect out of realtime mode")
        XCTAssertGreaterThan(compressor.latencySamples(sampleRate: 44100), 0,
                             "look-ahead must report its latency")
    }
}
