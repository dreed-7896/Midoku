import Foundation
import Security

enum TranslationSettings {
    static let providerKey = "Translation.provider"
    static let endpointKey = "Translation.endpoint"
    static let modelKey = "Translation.model"
    static let mistralModelKey = "Translation.mistralModel"

    static let defaultEndpoint = "https://api.openai.com/v1/chat/completions"
    static let defaultModel = "gpt-4.1-mini"
    static let mistralEndpoint = "https://api.mistral.ai/v1/chat/completions"
    static let defaultMistralModel = "mistral-small-latest"

    enum Provider: String {
        case builtIn = "built-in"
        /// Any OpenAI-compatible chat completions server, with a user-entered URL.
        case openAI = "openai"
        case mistral
    }

    // MARK: Languages

    static let sourceLanguageKey = "Translation.sourceLanguage"
    static let targetLanguageKey = "Translation.targetLanguage"
    /// Source setting that reads Japanese, Korean, Chinese and English and works out which one each page uses.
    static let automatic = "auto"

    /// Languages dialogue can be read in: Vision can recognize them and on-device translation covers most.
    static let sourceLanguages = ["ja", "ko", "zh-Hans", "zh-Hant", "en", "es", "fr", "de", "it", "pt", "ru", "uk",
                                  "vi", "th", "id", "tr", "pl", "nl"]
    /// Languages dialogue can be translated into.
    static let targetLanguages = ["en", "es", "fr", "de", "it", "pt", "ru", "uk", "ja", "ko", "zh-Hans", "zh-Hant",
                                  "vi", "th", "id", "tr", "pl", "nl", "ar", "hi"]

    /// The language dialogue is read in, or `automatic`.
    static var sourceLanguage: String {
        let stored = UserDefaults.standard.string(forKey: sourceLanguageKey) ?? automatic
        return stored == automatic || sourceLanguages.contains(stored) ? stored : automatic
    }

    /// The language translations are written in; the device language until one is picked.
    static var targetLanguage: String {
        if let stored = UserDefaults.standard.string(forKey: targetLanguageKey), targetLanguages.contains(stored) { return stored }
        return defaultTargetLanguage
    }

    static var defaultTargetLanguage: String {
        for identifier in Locale.preferredLanguages {
            let language = Locale.Language(identifier: identifier)
            guard let code = language.languageCode?.identifier else { continue }
            if code == "zh" { return language.script?.identifier == "Hant" || language.region?.identifier == "TW" ? "zh-Hant" : "zh-Hans" }
            if targetLanguages.contains(code) { return code }
        }
        return "en"
    }

    static func displayName(_ code: String) -> String {
        if code == automatic { return "Detect automatically" }
        return Locale.current.localizedString(forIdentifier: code) ?? code
    }

    /// Vision's names for a language, in priority order. Automatic covers the usual comic languages.
    static func recognitionLanguages(for code: String) -> [String] {
        switch code {
            case automatic: ["ja-JP", "ko-KR", "zh-Hans", "zh-Hant", "en-US"]
            case "ja": ["ja-JP"]
            case "ko": ["ko-KR"]
            case "zh-Hans": ["zh-Hans"]
            case "zh-Hant": ["zh-Hant"]
            case "en": ["en-US"]
            case "es": ["es-ES"]
            case "fr": ["fr-FR"]
            case "de": ["de-DE"]
            case "it": ["it-IT"]
            case "pt": ["pt-BR"]
            case "ru": ["ru-RU"]
            case "uk": ["uk-UA"]
            case "vi": ["vi-VT"]
            case "th": ["th-TH"]
            case "id": ["id-ID"]
            case "tr": ["tr-TR"]
            case "pl": ["pl-PL"]
            case "nl": ["nl-NL"]
            default: [code]
        }
    }

    static let autoTranslateKey = "Translation.autoTranslate"

    /// Pages translate as they come into view while translation is on. On by default on device;
    /// off by default for online providers, which charge per request.
    static var autoTranslate: Bool {
        UserDefaults.standard.object(forKey: autoTranslateKey) as? Bool ?? !usesAPI
    }

    /// Part of every saved translation's key, so changing languages translates pages again.
    static var languagePair: String { "\(sourceLanguage)>\(targetLanguage)" }

    static var provider: Provider {
        UserDefaults.standard.string(forKey: providerKey).flatMap(Provider.init(rawValue:)) ?? .builtIn
    }

    /// Whether dialogue is sent to a chat completions API rather than translated on device.
    static var usesAPI: Bool { provider != .builtIn }

    static var endpoint: String {
        provider == .mistral ? mistralEndpoint : UserDefaults.standard.string(forKey: endpointKey) ?? defaultEndpoint
    }

    static var model: String {
        provider == .mistral
            ? UserDefaults.standard.string(forKey: mistralModelKey) ?? defaultMistralModel
            : UserDefaults.standard.string(forKey: modelKey) ?? defaultModel
    }

    private static let service = "com.raahat.Midoku.translation"

    /// Each API provider keeps its own key, so switching providers does not lose either one.
    private static func account(for provider: Provider) -> String {
        provider == .mistral ? "apiKey.mistral" : "apiKey"
    }

    static var apiKey: String { apiKey(for: provider) }

    static func apiKey(for provider: Provider) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(for: provider),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func saveAPIKey(_ value: String, for provider: Provider) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account(for: provider)
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var item = query
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }
}
