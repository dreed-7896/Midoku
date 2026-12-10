//
//  SourceLanguage.swift
//  Midoku
//
//  Created by skitty on 8/25/26.
//

import Foundation

enum SourceLanguage {
    static let multi = "multi"

    static func primaryCode(for languages: [String]) -> String {
        languages.count == 1 ? languages[0] : multi
    }

    static func preferredCodes() -> Set<String> {
        Set([multi] + Locale.preferredLanguages.map(normalized))
    }

    static func compare(_ lhs: [String], _ rhs: [String]) -> ComparisonResult {
        compare(primaryCode(for: lhs), primaryCode(for: rhs))
    }

    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhs = normalized(lhs)
        let rhs = normalized(rhs)

        if lhs == rhs {
            return .orderedSame
        }

        if lhs == multi {
            return .orderedAscending
        }
        if rhs == multi {
            return .orderedDescending
        }

        let lhsName = displayName(for: lhs)
        let rhsName = displayName(for: rhs)

        let result = lhsName.localizedCaseInsensitiveCompare(rhsName)

        if result == .orderedSame {
            return lhs.localizedCaseInsensitiveCompare(rhs)
        }

        return result
    }

    static func displayName(for code: String) -> String {
        if normalized(code) == multi {
            return NSLocalizedString("MULTI_LANGUAGE")
        }
        return Locale.current.localizedString(forIdentifier: code) ?? code
    }

    static func normalized(_ code: String) -> String {
        guard code.lowercased() != multi else {
            return multi
        }

        return Locale(
            identifier: code.replacingOccurrences(of: "-", with: "_")
        )
        .languageCode?
        .lowercased() ?? code.lowercased()
    }

    /// Language names as titles and tags spell them ("[English]", "english", "Eng", "RAW").
    private static let namedLanguages: [String: String] = [
        "english": "en", "eng": "en", "en": "en",
        "japanese": "ja", "jp": "ja", "jap": "ja", "raw": "ja", "日本語": "ja",
        "chinese": "zh", "cn": "zh", "中文": "zh", "中国翻訳": "zh", "汉化": "zh", "漢化": "zh",
        "korean": "ko", "kr": "ko", "한국어": "ko",
        "spanish": "es", "español": "es", "espanol": "es", "esp": "es",
        "french": "fr", "français": "fr", "francais": "fr",
        "german": "de", "deutsch": "de",
        "portuguese": "pt", "português": "pt", "portugues": "pt", "pt-br": "pt-br", "ptbr": "pt-br",
        "russian": "ru", "русский": "ru",
        "italian": "it", "italiano": "it",
        "indonesian": "id", "indo": "id", "bahasa indonesia": "id",
        "vietnamese": "vi", "tiếng việt": "vi",
        "thai": "th", "polish": "pl", "polski": "pl", "turkish": "tr", "türkçe": "tr",
        "arabic": "ar", "العربية": "ar", "filipino": "fil", "tagalog": "fil"
    ]

    /// A language named on its own, like a tag ("english", "language:english").
    static func code(named text: String) -> String? {
        var name = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let colon = name.firstIndex(of: ":"), name[..<colon].trimmingCharacters(in: .whitespaces) == "language" {
            name = name[name.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return namedLanguages[name]
    }

    /// A language named in brackets in a title: "[English]", "(Eng)", "【中文】".
    static func code(inTitle title: String) -> String? {
        for match in title.matches(of: #/[\[\(【（{]([^\]\)】）}]{2,24})[\]\)】）}]/#) {
            for part in match.output.1.split(whereSeparator: { $0 == "," || $0 == "/" || $0 == "|" }) {
                if let code = code(named: String(part)) { return code }
            }
        }
        return nil
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()

        return values.filter {
            seen.insert($0).inserted
        }
    }
}
