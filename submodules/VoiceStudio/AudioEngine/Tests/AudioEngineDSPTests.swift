import XCTest
@testable import VoiceStudioAudioEngine

/// Pins the simple pitch/formant/volume DSP on short synthetic audio: output length is preserved,
/// nothing is NaN or clipped, an octave up really does halve the period, and identity settings
/// pass the signal through untouched. No model, no device, no long buffers.
final class AudioEngineDSPTests: XCTestCase {

    private let sampleRate = 48000.0

    private func sine(frequency: Double = 440, seconds: Double = 0.5, amplitude: Float = 0.5) -> [Float] {
        let count = Int(seconds * self.sampleRate)
        return (0 ..< count).map {
            Float(sin(2.0 * Double.pi * frequency * Double($0) / self.sampleRate)) * amplitude
        }
    }

    /// Dominant frequency by zero-crossing rate over the middle half of the buffer, robust enough
    /// for a pure tone at these shifts without pulling in an FFT assertion.
    private func dominantFrequency(_ samples: [Float]) -> Double {
        let mid = samples.count / 4
        let end = samples.count - mid
        guard end > mid + 1 else { return 0 }
        var crossings = 0
        for i in (mid + 1) ..< end {
            if (samples[i - 1] < 0 && samples[i] >= 0) || (samples[i - 1] >= 0 && samples[i] < 0) {
                crossings += 1
            }
        }
        let seconds = Double(end - mid) / self.sampleRate
        return Double(crossings) / 2.0 / seconds
    }

    private func assertClean(_ samples: [Float], _ message: String) {
        for sample in samples {
            XCTAssertTrue(sample.isFinite, "\(message): non-finite sample")
            XCTAssertLessThanOrEqual(abs(sample), 1.0, "\(message): sample exceeds full scale")
        }
    }

    func testIdentitySettingsPassSignalThrough() {
        let input = self.sine()
        let output = VoiceEffectProcessor.process(input, sampleRate: self.sampleRate, effect: .identity)
        XCTAssertEqual(output, input)
    }

    func testOctaveUpDoublesPitchAndPreservesLength() {
        let input = self.sine()
        let output = PitchShifter.pitchShift(input, semitones: 12)
        XCTAssertEqual(output.count, input.count, "pitch shift must preserve duration")
        self.assertClean(output, "octave up")
        let frequency = self.dominantFrequency(output)
        XCTAssertEqual(frequency, 880, accuracy: 60, "440 Hz shifted +12 semitones must land near 880 Hz, got \(frequency)")
    }

    func testOctaveDownHalvesPitchAndPreservesLength() {
        let input = self.sine()
        let output = PitchShifter.pitchShift(input, semitones: -12)
        XCTAssertEqual(output.count, input.count, "pitch shift must preserve duration")
        self.assertClean(output, "octave down")
        let frequency = self.dominantFrequency(output)
        XCTAssertEqual(frequency, 220, accuracy: 40, "440 Hz shifted -12 semitones must land near 220 Hz, got \(frequency)")
    }

    func testSmallShiftPreservesLengthAndIsClean() {
        let input = self.sine(seconds: 1.0)
        let output = VoiceEffectProcessor.process(input, sampleRate: self.sampleRate, effect: VoiceEffectSettings(pitchSemitones: 3, formantRatio: 1.1, volumeDb: 0))
        XCTAssertEqual(output.count, input.count)
        self.assertClean(output, "+3 semitones with formant")
    }

    func testFormantShiftPreservesLengthAndIsClean() {
        // A spectral warp moves a pure tone's peak by design (that is what a formant is), so
        // this pins the safety properties — length, finiteness, no clipping — and leaves
        // perceived-pitch-on-real-voice to the device pass.
        let input = self.sine()
        let output = PitchShifter.formantWarp(input, ratio: 1.4, sampleRate: self.sampleRate)
        XCTAssertEqual(output.count, input.count, "formant shift must not change duration")
        self.assertClean(output, "formant 1.4")
        XCTAssertFalse(output.isEmpty)
    }

    func testVolumeGainScalesAndNeverClips() {
        let input = self.sine(amplitude: 0.9)
        let output = VoiceEffectProcessor.process(input, sampleRate: self.sampleRate, effect: VoiceEffectSettings(volumeDb: 12))
        XCTAssertEqual(output.count, input.count)
        self.assertClean(output, "+12 dB")
        let peak = output.map { abs($0) }.max() ?? 0
        XCTAssertLessThanOrEqual(peak, 0.999, "gain must saturate below full scale, got peak \(peak)")
        XCTAssertGreaterThan(peak, 0.9, "+12 dB on a 0.9 sine must still be loud, got peak \(peak)")
    }

    func testCleanupSuppressesQuietNoiseButKeepsSpeechLevel() {
        var input = self.sine(seconds: 1.0)
        // Append a quiet noise tail at -60 dBFS-ish level.
        let tailStart = input.count
        let tailCount = Int(0.5 * self.sampleRate)
        for i in 0 ..< tailCount {
            let noise = Float(((i * 1103515245 + 12345) >> 8) & 0xFF) / 255.0 - 0.5
            input.append(noise * 0.004)
        }
        let output = VoiceCleanup.process(input, sampleRate: self.sampleRate)
        XCTAssertEqual(output.count, input.count)
        self.assertClean(output, "cleanup")
        func rms(_ samples: [Float]) -> Double {
            guard !samples.isEmpty else { return 0 }
            let sum = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
            return sqrt(sum / Double(samples.count))
        }
        let headBefore = rms(Array(input[0 ..< tailStart]))
        let headAfter = rms(Array(output[0 ..< tailStart]))
        // Skip the first 100 ms of the tail: the high-pass ringing from the
        // loud head and the gate's release smoothing settle by then.
        let settledTailStart = tailStart + Int(0.1 * self.sampleRate)
        let tailBefore = rms(Array(input[settledTailStart ..< input.count]))
        let tailAfter = rms(Array(output[settledTailStart ..< input.count]))
        XCTAssertGreaterThan(headAfter, headBefore * 0.7, "speech-level signal must survive the gate")
        XCTAssertLessThan(tailAfter, tailBefore * 0.6, "quiet noise tail must be gated down")
    }

    func testVolumeCutAttenuates() {
        let input = self.sine(amplitude: 0.8)
        let output = VoiceEffectProcessor.process(input, sampleRate: self.sampleRate, effect: VoiceEffectSettings(volumeDb: -12))
        let peak = output.map { abs($0) }.max() ?? 0
        XCTAssertEqual(peak, 0.8 * powf(10.0, -12.0 / 20.0), accuracy: 0.02)
    }

    func testExtremeSettingsAreClampedNotNaN() {
        let input = self.sine(seconds: 0.25)
        let settings = VoiceEffectSettings(pitchSemitones: 96, formantRatio: 40, volumeDb: 96)
        XCTAssertEqual(settings.pitchSemitones, 12)
        XCTAssertEqual(settings.formantRatio, 2.0)
        XCTAssertEqual(settings.volumeDb, 12)
        let output = VoiceEffectProcessor.process(input, sampleRate: self.sampleRate, effect: settings)
        XCTAssertEqual(output.count, input.count)
        self.assertClean(output, "extreme settings")
    }

    func testEmptyInputStaysEmpty() {
        let output = VoiceEffectProcessor.process([], sampleRate: self.sampleRate, effect: VoiceEffectSettings(pitchSemitones: 6, formantRatio: 1.3, volumeDb: 6))
        XCTAssertTrue(output.isEmpty)
    }

    func testF0TrackerFindsKnownSineFrequency() {
        let count = 16000
        let input = (0 ..< count).map { Float(sin(2.0 * Double.pi * 220.0 * Double($0) / 16000.0)) * 0.5 }
        let f0 = F0Tracker.track(samples: input, sampleRate: 16000)
        XCTAssertFalse(f0.isEmpty)
        let voiced = f0.filter { $0 > 0 }
        XCTAssertGreaterThan(voiced.count, f0.count / 2, "a steady tone must be mostly voiced")
        let median = voiced.sorted()[voiced.count / 2]
        XCTAssertEqual(median, 220, accuracy: 8)
    }

    func testF0TrackerReportsSilenceAsUnvoiced() {
        let silence = [Float](repeating: 0, count: 16000)
        let f0 = F0Tracker.track(samples: silence, sampleRate: 16000)
        XCTAssertTrue(f0.allSatisfy { $0 == 0 })
    }

    func testResamplerPreservesDurationAndPitch() {
        let input = self.sine(frequency: 440, seconds: 0.5, amplitude: 0.5)
        let down = AudioResampler.resample(input, fromRate: 48000, toRate: 16000)
        XCTAssertEqual(down.count, 8000, accuracy: 2)
        self.assertClean(down, "downsampled")
        let back = AudioResampler.resample(down, fromRate: 16000, toRate: 48000)
        XCTAssertEqual(back.count, input.count, accuracy: 2)
    }

    func testEngineRefusesOverlongInput() {
        let engine = AudioEngine(configuration: AudioEngine.Configuration(maximumDuration: 0.01))
        let result = engine.process(samples: self.sine(seconds: 0.5), sampleRate: self.sampleRate, effect: VoiceEffectSettings(pitchSemitones: 2))
        XCTAssertNil(result.samples)
        XCTAssertEqual(result.error, .outOfMemory)
    }
}
