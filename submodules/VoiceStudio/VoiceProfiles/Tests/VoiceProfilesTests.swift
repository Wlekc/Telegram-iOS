import XCTest
@testable import VoiceStudioVoiceProfiles
import VoiceStudioAudioEngine

/// Pins the resolution rule the pipeline depends on: a chat's bound profile, else the global
/// default, else nil (which means "send the original"). Plus the invariants a profile store must
/// keep — one global default at a time, empty names rejected, a deleted profile unbinds its chats.
final class VoiceProfilesTests: XCTestCase {

    private func store() -> VoiceProfileStore {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("voice-studio-profiles-\(UUID().uuidString.lowercased())")
        return VoiceProfileStore(directory: directory)
    }

    func testEmptyNameIsRejected() {
        let store = self.store()
        do {
            _ = try store.save(VoiceProfile(name: "   ", chain: AudioEffectFactory.Preset.natural.spec))
            XCTFail("an empty name must be rejected")
        } catch {
            XCTAssertEqual(error as? VoiceProfileError, .invalidName)
        }
    }

    func testOnlyOneGlobalDefaultAtATime() throws {
        let store = self.store()
        let first = try store.save(VoiceProfile(name: "first", chain: AudioEffectFactory.Preset.natural.spec, isGlobalDefault: true))
        let second = try store.save(VoiceProfile(name: "second", chain: AudioEffectFactory.Preset.podcast.spec, isGlobalDefault: true))

        let defaults = store.all().filter { $0.isGlobalDefault }
        XCTAssertEqual(defaults.count, 1, "there must be exactly one global default")
        XCTAssertEqual(defaults.first?.id, second.id, "saving a new default must clear the old one")
        XCTAssertFalse(store.profile(id: first.id)!.isGlobalDefault, "the old default must be cleared")
    }

    func testResolutionFallsThroughToDefault() {
        let store = self.store()
        let default_ = try! store.save(VoiceProfile(name: "default", chain: AudioEffectFactory.Preset.natural.spec, isGlobalDefault: true))
        let resolved = store.resolve(forChat: "peer-123")
        XCTAssertEqual(resolved?.id, default_.id, "a chat with no binding must fall through to the default")
    }

    func testBoundProfileOverridesDefault() {
        let store = self.store()
        let default_ = try! store.save(VoiceProfile(name: "default", chain: AudioEffectFactory.Preset.natural.spec, isGlobalDefault: true))
        let bound = try! store.save(VoiceProfile(name: "bound", chain: AudioEffectFactory.Preset.radio.spec))
        _ = default_

        store.bind(profileId: bound.id, toChat: "peer-9")
        XCTAssertEqual(store.resolve(forChat: "peer-9")?.id, bound.id, "a binding must win over the default")
        XCTAssertEqual(store.resolve(forChat: "peer-1")?.id, default_.id, "an unbound chat still falls through")
    }

    func testDeletingProfileUnbindsItsChats() {
        let store = self.store()
        let profile = try! store.save(VoiceProfile(name: "to-delete", chain: AudioEffectFactory.Preset.natural.spec))
        store.bind(profileId: profile.id, toChat: "peer-9")
        XCTAssertEqual(store.boundProfileId(forChat: "peer-9"), profile.id)

        store.delete(id: profile.id)
        XCTAssertNil(store.boundProfileId(forChat: "peer-9"), "deleting a profile must unbind its chats")
    }

    func testBindingUnknownProfileIdIsRejected() {
        let store = self.store()
        store.bind(profileId: "does-not-exist", toChat: "peer-9")
        XCTAssertNil(store.boundProfileId(forChat: "peer-9"), "a binding to an unknown profile must not stick")
    }

    func testNilProfileMeansNoProcessing() {
        let store = self.store()
        XCTAssertNil(store.resolve(forChat: "peer-1"), "with no profiles at all, resolution is nil")
    }

    func testProfileRoundTripsThroughStorage() throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("voice-studio-profiles-\(UUID().uuidString.lowercased())")
        let store = VoiceProfileStore(directory: directory)
        let profile = try store.save(VoiceProfile(
            name: "reloaded",
            chain: AudioEffectFactory.Preset.radio.spec,
            modelIdentifier: "model-x",
            mode: .quick,
            isGlobalDefault: true
        ))

        // A fresh store at the same path must see the same profile, which is what persistence is
        // for — the settings screen and the pipeline read the same data.
        let reopened = VoiceProfileStore(directory: directory)
        let reloaded = reopened.profile(id: profile.id)
        XCTAssertEqual(reloaded?.name, profile.name)
        XCTAssertEqual(reloaded?.mode, .quick)
        XCTAssertEqual(reloaded?.modelIdentifier, "model-x")
        XCTAssertTrue(reopened.resolve(forChat: "any")?.id == profile.id)
    }
}
