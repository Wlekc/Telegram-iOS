import Foundation
import SwiftSignalKit
import VoiceStudioAudioEngine

public enum VoiceProfileError: Error, Equatable {
    case notFound
    case invalidName
    case storageUnavailable
}

/// One saved voice configuration: the simple effect (pitch/formant/volume), an optional model,
/// and a processing mode.
///
/// A profile is pure data. It carries no DSP objects and no model handles, so it can be stored
/// and loaded without pulling a model into memory — the engine asks for the model only when a
/// recording is processed.
public struct VoiceProfile: Equatable {
    public var id: String
    public var name: String
    /// The simple effect: pitch in semitones, formant ratio, volume in decibels.
    public var effect: VoiceEffectSettings
    /// Identifier of the model to use, or nil for effect-only processing.
    public var modelIdentifier: String?
    public var mode: ProcessingMode
    /// Whether this profile is the fallback for chats with no profile of their own.
    public var isGlobalDefault: Bool
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        effect: VoiceEffectSettings = VoiceEffectPreset.natural.settings,
        modelIdentifier: String? = nil,
        mode: ProcessingMode = .studio,
        isGlobalDefault: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.effect = effect
        self.modelIdentifier = modelIdentifier
        self.mode = mode
        self.isGlobalDefault = isGlobalDefault
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

extension VoiceProfile: Codable {
    private enum CodingKeys: String, CodingKey {
        case id, name, effect, modelIdentifier, mode, isGlobalDefault, createdAt, updatedAt
        case legacyChain = "chain"
    }

    /// The pre-simplification profile shape: an effect chain of identifier/parameter pairs. Only
    /// the pitch-shift entry carries over (ratio to semitones, formant ratio); the removed
    /// effects (noise reduction, compressor, EQ, ...) are dropped, which degrades an old profile
    /// to the pitch/formant it had instead of losing it entirely.
    private struct LegacyChain: Decodable {
        struct LegacyEffect: Decodable {
            var identifier: String
            var parameters: [String: Float]
        }
        var effects: [LegacyEffect]

        var migratedSettings: VoiceEffectSettings {
            var semitones: Float = 0
            var formant: Float = 1
            for effect in self.effects where effect.identifier == "pitchShift" {
                if let pitch = effect.parameters["pitch"], pitch > 0 {
                    semitones = 12 * log2(pitch)
                }
                if let value = effect.parameters["formant"] {
                    formant = value
                }
            }
            return VoiceEffectSettings(pitchSemitones: semitones, formantRatio: formant, volumeDb: 0)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        if let effect = try container.decodeIfPresent(VoiceEffectSettings.self, forKey: .effect) {
            self.effect = effect
        } else if let legacy = try container.decodeIfPresent(LegacyChain.self, forKey: .legacyChain) {
            self.effect = legacy.migratedSettings
        } else {
            self.effect = .identity
        }
        self.modelIdentifier = try container.decodeIfPresent(String.self, forKey: .modelIdentifier)
        self.mode = try container.decodeIfPresent(ProcessingMode.self, forKey: .mode) ?? .studio
        self.isGlobalDefault = try container.decodeIfPresent(Bool.self, forKey: .isGlobalDefault) ?? false
        self.createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(self.id, forKey: .id)
        try container.encode(self.name, forKey: .name)
        try container.encode(self.effect, forKey: .effect)
        if let modelIdentifier = self.modelIdentifier {
            try container.encode(modelIdentifier, forKey: .modelIdentifier)
        }
        try container.encode(self.mode, forKey: .mode)
        try container.encode(self.isGlobalDefault, forKey: .isGlobalDefault)
        try container.encode(self.createdAt, forKey: .createdAt)
        try container.encode(self.updatedAt, forKey: .updatedAt)
    }
}

/// Stores voice profiles and resolves which one applies to a given chat.
///
/// The resolution rule, in order:
///
/// 1. A profile bound to the chat.
/// 2. The global default profile.
/// 3. nil — meaning "do not process", which is the correct answer when Voice Studio is switched
///    off or the user has never set anything up. Every caller treats nil as "send the original".
public final class VoiceProfileStore: @unchecked Sendable {
    private let queue = DispatchQueue(label: "VoiceStudio.VoiceProfileStore")
    private let fileManager = FileManager.default
    private let directory: URL
    private let profilesURL: URL
    private let bindingsURL: URL

    private var profiles: [String: VoiceProfile] = [:]
    /// chat peer id (as a string) → profile id.
    private var bindings: [String: String] = [:]

    public init(directory: URL? = nil) {
        let base = directory ?? Self.defaultDirectory()
        self.directory = base
        self.profilesURL = base.appendingPathComponent("profiles.json")
        self.bindingsURL = base.appendingPathComponent("bindings.json")
        if directory == nil {
            Self.migrateFromLegacyDirectory(to: base)
        }
        self.load()
    }

    /// Profiles are user data, so they live in Application Support, which the system does not
    /// purge. `Caches` — where this used to point — can be emptied under disk pressure, taking
    /// every saved profile and chat binding with it.
    public static func defaultDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return support.appendingPathComponent("voice-studio/profiles", isDirectory: true)
    }

    /// The directory the store used before profiles moved out of `Caches`.
    private static func legacyDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return caches.appendingPathComponent("voice-studio/profiles", isDirectory: true)
    }

    /// Move the files from the old location to the new one, once. A move rather than a copy: a
    /// leftover copy in `Caches` would be purged at some point anyway, and a half-migrated pair of
    /// files is worse than one authoritative set. Only files the new directory does not already
    /// have are moved, so an existing store always wins over an older one, and a failure leaves
    /// the legacy file in place for the next launch to try again rather than throwing into init.
    private static func migrateFromLegacyDirectory(to destination: URL) {
        let legacy = Self.legacyDirectory()
        guard legacy != destination else { return }
        let fileManager = FileManager.default
        for name in ["profiles.json", "bindings.json"] {
            let source = legacy.appendingPathComponent(name)
            let target = destination.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: source.path), !fileManager.fileExists(atPath: target.path) else { continue }
            do {
                try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
                try fileManager.moveItem(at: source, to: target)
            } catch {
                // Migration failure must not stop the store from opening: in-memory state starts
                // empty, the legacy file stays where it is, and the next launch retries.
            }
        }
    }

    // MARK: - Persistence

    private func load() {
        if let data = try? Data(contentsOf: self.profilesURL),
           let objects = try? JSONDecoder().decode([String: VoiceProfile].self, from: data) {
            self.profiles = objects
        }
        if let data = try? Data(contentsOf: self.bindingsURL),
           let objects = try? JSONDecoder().decode([String: String].self, from: data) {
            self.bindings = objects
        }
    }

    private func save() {
        do {
            try self.fileManager.createDirectory(at: self.directory, withIntermediateDirectories: true)
            let profileData = try JSONEncoder().encode(self.profiles)
            try profileData.write(to: self.profilesURL, options: .atomic)
            let bindingData = try JSONEncoder().encode(self.bindings)
            try bindingData.write(to: self.bindingsURL, options: .atomic)
        } catch {
            // Persistence failure must not throw into the caller's processing path: the in-memory
            // state stays correct, and the next successful save catches up. A profile that cannot
            // be written is a nuisance; a recording that cannot be sent is not acceptable.
        }
    }

    // MARK: - CRUD

    public func all() -> [VoiceProfile] {
        return self.queue.sync {
            return self.profiles.values.sorted {
                if $0.isGlobalDefault != $1.isGlobalDefault {
                    return $0.isGlobalDefault
                }
                return $0.createdAt < $1.createdAt
            }
        }
    }

    public func profile(id: String) -> VoiceProfile? {
        return self.queue.sync { self.profiles[id] }
    }

    /// Create or update. An empty name is rejected rather than stored, because the name is what the
    /// picker shows and a blank row is unusable.
    @discardableResult
    public func save(_ profile: VoiceProfile) throws -> VoiceProfile {
        let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64 else {
            throw VoiceProfileError.invalidName
        }

        return self.queue.sync {
            var stored = profile
            stored.name = name
            stored.updatedAt = Date()

            // Only one profile may be the global default: saving one as default clears the others.
            if stored.isGlobalDefault {
                for (id, existing) in self.profiles where id != stored.id && existing.isGlobalDefault {
                    self.profiles[id] = VoiceProfile(
                        id: existing.id,
                        name: existing.name,
                        effect: existing.effect,
                        modelIdentifier: existing.modelIdentifier,
                        mode: existing.mode,
                        isGlobalDefault: false,
                        createdAt: existing.createdAt,
                        updatedAt: Date()
                    )
                }
            }

            self.profiles[stored.id] = stored
            self.save()
            return stored
        }
    }

    public func delete(id: String) {
        self.queue.sync {
            self.profiles.removeValue(forKey: id)
            // Drop any chat bound to a profile that no longer exists, so resolution falls through
            // to the default rather than pointing at nothing.
            for (peerId, profileId) in self.bindings where profileId == id {
                self.bindings.removeValue(forKey: peerId)
            }
            self.save()
        }
    }

    public func deleteAll() {
        self.queue.sync {
            self.profiles.removeAll()
            self.bindings.removeAll()
            self.save()
        }
    }

    // MARK: - Per-chat bindings

    public func bind(profileId: String?, toChat peerId: String) {
        self.queue.sync {
            if let profileId = profileId, self.profiles[profileId] != nil {
                self.bindings[peerId] = profileId
            } else {
                self.bindings.removeValue(forKey: peerId)
            }
            self.save()
        }
    }

    public func boundProfileId(forChat peerId: String) -> String? {
        return self.queue.sync { self.bindings[peerId] }
    }

    public func bindingsForProfile(id: String) -> [String] {
        return self.queue.sync {
            return self.bindings.filter { $0.value == id }.map { $0.key }.sorted()
        }
    }

    public func clearBindings(forChat peerId: String) {
        self.queue.sync {
            self.bindings.removeValue(forKey: peerId)
            self.save()
        }
    }

    // MARK: - Resolution

    public func globalDefault() -> VoiceProfile? {
        return self.queue.sync { self.profiles.values.first(where: { $0.isGlobalDefault }) }
    }

    /// The profile that applies to a chat, or nil when none does.
    public func resolve(forChat peerId: String?) -> VoiceProfile? {
        return self.queue.sync {
            if let peerId = peerId, let boundId = self.bindings[peerId], let bound = self.profiles[boundId] {
                return bound
            }
            return self.profiles.values.first(where: { $0.isGlobalDefault })
        }
    }

    /// A fresh profile seeded from a preset, ready to be renamed by the user.
    public func makeProfile(name: String, preset: VoiceEffectPreset) -> VoiceProfile {
        return VoiceProfile(name: name, effect: preset.settings, mode: .studio)
    }
}
