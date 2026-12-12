import Foundation

public enum WleGramConfigurationError: Error {
    case oversizedFile
    case unsupportedVersion
    case tooManyExceptions
    case duplicateExceptions
}

public enum WleGramConfiguration {
    private struct Document: Codable {
        let version: Int
        let ghostMode: WleGramAccountSettings
    }

    public static func decode(_ data: Data) throws -> WleGramAccountSettings {
        guard data.count <= 65_536 else {
            throw WleGramConfigurationError.oversizedFile
        }
        let document = try JSONDecoder().decode(Document.self, from: data)
        guard document.version == 1 else {
            throw WleGramConfigurationError.unsupportedVersion
        }
        try self.validate(document.ghostMode)
        return document.ghostMode
    }

    public static func encode(_ settings: WleGramAccountSettings) throws -> Data {
        try self.validate(settings)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Document(version: 1, ghostMode: settings))
        guard data.count <= 65_536 else {
            throw WleGramConfigurationError.oversizedFile
        }
        return data
    }

    private static func validate(_ settings: WleGramAccountSettings) throws {
        guard settings.excludedChatIds.count <= 256 else {
            throw WleGramConfigurationError.tooManyExceptions
        }
        guard Set(settings.excludedChatIds).count == settings.excludedChatIds.count else {
            throw WleGramConfigurationError.duplicateExceptions
        }
    }
}
