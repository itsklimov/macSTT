import Foundation
import Logging

enum SttLanguage: String, Sendable, CaseIterable {
    case english
    case multilingual

    var displayName: String {
        switch self {
        case .english:
            "English"
        case .multilingual:
            "25 languages"
        }
    }
}

enum SttConfigError: LocalizedError {
    case encodeTriggersFailed(Error)

    var errorDescription: String? {
        switch self {
        case .encodeTriggersFailed:
            "The shortcut could not be saved."
        }
    }
}

struct SttConfig: Sendable {
    var language: SttLanguage
    var triggers: [TriggerBinding]

    private static let logger = Logger(label: "com.wixfi.stt.config")
    private static let languageKey = "stt.language"
    private static let triggersKey = "stt.triggers"
    static let defaultTriggers: [TriggerBinding] = [.keyboard(keyCode: 1, modifiers: 0xC0000)] // ⌃⌥S

    static func load(defaults: UserDefaults = .standard) -> SttConfig {
        return SttConfig(
            language: SttLanguage(rawValue: defaults.string(forKey: languageKey) ?? "") ?? .english,
            triggers: loadTriggers(defaults: defaults)
        )
    }

    func save(defaults: UserDefaults = .standard) throws {
        let triggerData: Data
        do {
            triggerData = try JSONEncoder().encode(triggers)
        } catch {
            Self.logger.error("Failed to encode trigger config: \(error)")
            throw SttConfigError.encodeTriggersFailed(error)
        }

        defaults.set(language.rawValue, forKey: Self.languageKey)
        defaults.set(triggerData, forKey: Self.triggersKey)
    }

    private static func loadTriggers(defaults: UserDefaults) -> [TriggerBinding] {
        guard let data = defaults.data(forKey: triggersKey) else { return defaultTriggers }
        do {
            return try JSONDecoder().decode([TriggerBinding].self, from: data)
        } catch {
            logger.error("Failed to decode trigger config, using the default trigger: \(error)")
            defaults.removeObject(forKey: triggersKey)
            return defaultTriggers
        }
    }
}
