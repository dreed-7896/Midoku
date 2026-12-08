import Foundation
import NaturalLanguage
import Translation

/// Apple's on-device translation: picks the languages, checks they can be used, and translates
/// dialogue with a session, line by line when a batch fails.
enum OnDeviceTranslation {
    enum Readiness {
        /// Both languages are on the device; a session can be made straight away.
        case installed
        /// The languages can be downloaded; the system asks first.
        case needsDownload
        case unsupported
    }

    static var target: Locale.Language { Locale.Language(identifier: TranslationSettings.targetLanguage) }

    /// The language to translate from: the setting, or the dominant language of the dialogue when
    /// it is set to detect. Nil when it can't be told; the system then works it out or asks.
    static func source(for texts: [String]) -> Locale.Language? {
        let setting = TranslationSettings.sourceLanguage
        if setting != TranslationSettings.automatic { return Locale.Language(identifier: setting) }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(texts.joined(separator: "\n"))
        guard let language = recognizer.dominantLanguage, language != .undetermined else { return nil }
        return Locale.Language(identifier: language.rawValue)
    }

    static func sameLanguage(_ lhs: Locale.Language, _ rhs: Locale.Language) -> Bool {
        guard let left = lhs.languageCode, left == rhs.languageCode else { return false }
        // Simplified and Traditional Chinese still need translating between them.
        return left.identifier != "zh" || lhs.script == rhs.script || lhs.script == nil || rhs.script == nil
    }

    static func readiness(from source: Locale.Language, to target: Locale.Language) async -> Readiness {
        switch await LanguageAvailability().status(from: source, to: target) {
            case .installed: .installed
            case .supported: .needsDownload
            case .unsupported: .unsupported
            @unknown default: .unsupported
        }
    }

    static func name(_ language: Locale.Language) -> String {
        Locale.current.localizedString(forIdentifier: language.minimalIdentifier) ?? language.minimalIdentifier
    }

    /// Translates every region it can. The batch goes first; lines it leaves out (or all of them,
    /// if it fails) are sent one at a time. Throws only when nothing could be translated.
    static func translate(_ regions: [TranslationRegion], session: TranslationSession) async throws -> [Int: String] {
        var translations: [Int: String] = [:]
        var failure: Error?
        let requests = regions.map { TranslationSession.Request(sourceText: $0.sourceText, clientIdentifier: String($0.id)) }
        do {
            for response in try await session.translations(from: requests) {
                guard let id = response.clientIdentifier.flatMap({ Int($0) }), translations[id] == nil else { continue }
                let text = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { translations[id] = text }
            }
        } catch {
            try Task.checkCancellation()
            failure = error
        }
        for region in regions where translations[region.id] == nil {
            try Task.checkCancellation()
            do {
                let text = try await session.translate(region.sourceText).targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { translations[region.id] = text }
            } catch {
                failure = failure ?? error
            }
        }
        if translations.isEmpty, let failure { throw failure }
        return translations
    }
}
