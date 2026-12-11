import XCTest
@testable import VoiceStudioProcessing
@testable import VoiceStudioAudioEngine
import VoiceStudioAudioIO
import VoiceStudioVoiceProfiles

/// Pins the one contract the whole feature lives on: `process` returns either the processed audio
/// or the original bytes, never neither. The original is sent on every failure path, which is what
/// makes "a processing failure must not block sending the original" structurally true.
final class ProcessingTests: XCTestCase {

    func testNoProfileReturnsOriginalUnchanged() {
        let processor = VoiceMessageProcessor()
        let original = try! OggOpusCodec.encode(samples: Self.sine(seconds: 0.5))
        let result = processor.process(
            VoiceMessageProcessor.Input(original: original, profile: nil, mode: .studio)
        )
        XCTAssertEqual(result.data, original)
        XCTAssertTrue(result.isOriginal)
        XCTAssertNil(result.reason)
    }

    func testDecodeFailureReturnsOriginal() {
        let processor = VoiceMessageProcessor()
        let profile = VoiceProfile(name: "test", effect: VoiceEffectPreset.deep.settings)
        let garbage = Data(repeating: 0xAB, count: 4096)
        let result = processor.process(
            VoiceMessageProcessor.Input(original: garbage, profile: profile, mode: .studio)
        )
        // The original is handed back; the failure is recorded for the UI, not hidden.
        XCTAssertEqual(result.data, garbage)
        XCTAssertTrue(result.isOriginal)
        XCTAssertEqual(result.reason, .decodeFailed)
        XCTAssertNotNil(result.statusText, "a failure the user would notice must carry a message")
    }

    func testSuccessfulProcessingReturnsProcessedAudio() throws {
        let processor = VoiceMessageProcessor()
        // A profile that lowers pitch, so the output is observably different from the input.
        let profile = VoiceProfile(name: "test", effect: VoiceEffectSettings(pitchSemitones: -5, formantRatio: 0.85, volumeDb: 0))

        let original = try OggOpusCodec.encode(samples: Self.noisyVoice(seconds: 2.0))
        let result = processor.process(
            VoiceMessageProcessor.Input(original: original, profile: profile, mode: .studio)
        )

        XCTAssertFalse(result.isOriginal, "a valid message through a working effect must be processed")
        XCTAssertNil(result.reason)
        XCTAssertGreaterThan(result.data.count, 0, "the processed output must be a non-empty file")
        XCTAssertNotEqual(result.data, original, "a -5 semitone shift must change the bytes")
    }

    func testIdentityEffectReturnsOriginalUnchanged() {
        let processor = VoiceMessageProcessor()
        let profile = VoiceProfile(name: "test", effect: .identity)
        let original = try! OggOpusCodec.encode(samples: Self.sine(seconds: 1.0))

        let result = processor.process(
            VoiceMessageProcessor.Input(original: original, profile: profile, mode: .studio)
        )
        // Identity is "Original" by definition: no decode, no encode, byte-identical out.
        XCTAssertEqual(result.data, original)
        XCTAssertTrue(result.isOriginal)
        XCTAssertNil(result.reason)
    }

    func testFailurePathStillYieldsSendableData() {
        let processor = VoiceMessageProcessor()
        let profile = VoiceProfile(name: "test", effect: VoiceEffectPreset.deep.settings)
        let original = try! OggOpusCodec.encode(samples: Self.sine(seconds: 1.0))

        let result = processor.process(
            VoiceMessageProcessor.Input(original: original, profile: profile, mode: .studio)
        )
        XCTAssertFalse(result.data.isEmpty)
        XCTAssertTrue(result.data == original || result.isOriginal == false)
    }

    func testLowPowerStillProcessesSimpleEffect() {
        // The simple effect is cheap enough that low-power does not change the path: it still
        // produces output and never crashes or empties the result.
        let processor = VoiceMessageProcessor()
        let profile = VoiceProfile(name: "test", effect: VoiceEffectPreset.bright.settings)
        let original = try! OggOpusCodec.encode(samples: Self.sine(seconds: 0.5))
        let result = processor.process(
            VoiceMessageProcessor.Input(original: original, profile: profile, mode: .studio, lowPower: true)
        )
        XCTAssertFalse(result.data.isEmpty)
        XCTAssertFalse(result.isOriginal)
    }
}

extension ProcessingTests {
    /// A sine tone at 440 Hz, long enough that the encoder has whole 20 ms frames.
    static func sine(seconds: Double, sampleRate: Double = 48000) -> [Float] {
        let count = Int(seconds * sampleRate)
        return (0 ..< count).map {
            Float(sin(2.0 * Double.pi * 440.0 * Double($0) / sampleRate)) * 0.3
        }
    }

    /// A sine plus a noise floor, so the effect has something non-trivial to transform.
    static func noisyVoice(seconds: Double, sampleRate: Double = 48000) -> [Float] {
        let count = Int(seconds * sampleRate)
        var output = [Float]()
        output.reserveCapacity(count)
        var seed: UInt64 = 0x1234_5678
        for i in 0 ..< count {
            seed = seed &* 6364136203862100761 &+ 1
            let noise = Float(Int((seed >> 32) % 2000) - 1000) / 1000.0 * 0.03
            let tone = Float(sin(2.0 * Double.pi * 300.0 * Double(i) / sampleRate)) * 0.25
            output.append(tone + noise)
        }
        return output
    }
}
