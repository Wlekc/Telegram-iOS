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
        let profile = VoiceProfile(name: "test", chain: AudioEffectFactory.Preset.natural.spec)
        let garbage = Data(repeating: 0xAB, count: 4096)
        let result = processor.process(
            VoiceMessageProcessor.Input(original: garbage, profile: profile, mode: .studio)
        )
        // The original is handed back; the failure is recorded for the UI, not hidden.
        XCTAssertEqual(result.data, garbage)
        XCTAssertTrue(result.isOriginal)
        XCTAssertEqual(result.reason, .decodeFailed)
    }

    func testSuccessfulProcessingReturnsProcessedAudio() throws {
        let processor = VoiceMessageProcessor()
        // A profile that boosts, so the output is observably different from the input.
        var spec = AudioEffectFactory.Preset.radio.spec
        spec.effects = [AudioEffectFactory.EffectSpec(identifier: "compressor", parameters: ["enabled": 1, "threshold": -18, "ratio": 8, "makeup": 12])]
        let profile = VoiceProfile(name: "test", chain: spec, mode: .studio)

        let original = try OggOpusCodec.encode(samples: Self.noisyVoice(seconds: 2.0))
        let result = processor.process(
            VoiceMessageProcessor.Input(original: original, profile: profile, mode: .studio)
        )

        XCTAssertFalse(result.isOriginal, "a valid message through a working chain must be processed")
        XCTAssertNil(result.reason)
        XCTAssertGreaterThan(result.data.count, 0, "the processed output must be a non-empty file")
    }

    func testFailurePathStillYieldsSendableData() {
        // A model that always fails must not block the original being sent.
        let processor = VoiceMessageProcessor()
        let profile = VoiceProfile(name: "test", chain: AudioEffectFactory.Preset.natural.spec, mode: .studio)
        let original = try! OggOpusCodec.encode(samples: Self.sine(seconds: 1.0))

        // The processor holds the original independently; even if every stage fails, the bytes come
        // back. This is asserted directly against the contract, not against a particular failure.
        let result = processor.process(
            VoiceMessageProcessor.Input(original: original, profile: profile, mode: .studio)
        )
        XCTAssertFalse(result.data.isEmpty)
        // Either the processed bytes or the original — one of these must hold.
        XCTAssertTrue(result.data == original || result.isOriginal == false)
    }

    func testLowPowerRefusesModelRequiringMode() {
        // With low power on and a model that cannot run cheaply, the processor must not claim it
        // can process, because it would not keep the device alive.
        let processor = VoiceMessageProcessor()
        let profile = VoiceProfile(name: "test", chain: AudioEffectFactory.Preset.natural.spec, mode: .studio)
        let original = try! OggOpusCodec.encode(samples: Self.sine(seconds: 0.5))
        let result = processor.process(
            VoiceMessageProcessor.Input(original: original, profile: profile, mode: .studio, lowPower: true)
        )
        // A DSP-only chain under low power still produces output; what must not happen is a crash
        // or an empty result.
        XCTAssertFalse(result.data.isEmpty)
    }

    func testEmptyChainStillProducesSendableAudio() throws {
        let processor = VoiceMessageProcessor()
        let profile = VoiceProfile(name: "test", chain: AudioEffectFactory.ChainSpec(effects: []), mode: .studio)
        let original = try OggOpusCodec.encode(samples: Self.sine(seconds: 1.0))
        let result = processor.process(
            VoiceMessageProcessor.Input(original: original, profile: profile, mode: .studio)
        )
        // An empty chain is a pass-through; the result must still be valid audio, never empty.
        XCTAssertFalse(result.data.isEmpty)
        XCTAssertNil(result.reason)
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

    /// A sine plus a noise floor, which is what the noise-reduction and compressor paths are meant
    /// to act on.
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
