import Foundation

/// A video module: a Sora-format manifest and the script it points to.
struct MCVideoModule: Codable, Identifiable, Hashable, Sendable {
    /// The manifest's address; titles in the library refer to it.
    var id: String
    var name: String
    var iconURL: String?
    var author: String?
    var version: String
    var language: String?
    var baseURL: String?
    var searchURL: String?
    var scriptURL: String
    /// The script does its own requests; otherwise it is given the page's HTML.
    var isAsync: Bool
    var enabled = true

    init(manifest: Manifest, id: String, scriptURL: URL) {
        self.id = id
        name = manifest.sourceName
        iconURL = manifest.iconUrl
        author = manifest.author?.name
        version = manifest.version?.value ?? "1"
        language = manifest.language
        baseURL = manifest.baseUrl
        searchURL = manifest.searchBaseUrl
        self.scriptURL = scriptURL.absoluteString
        isAsync = manifest.asyncJS ?? false
    }

    struct Manifest: Decodable {
        struct Author: Decodable { var name: String? }
        /// Versions are written as text or as a number.
        struct Version: Decodable {
            let value: String
            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let text = try? container.decode(String.self) { value = text }
                else { value = String(try container.decode(Double.self)) }
            }
        }
        var sourceName: String
        var iconUrl: String?
        var author: Author?
        var version: Version?
        var language: String?
        var baseUrl: String?
        var searchBaseUrl: String?
        var scriptUrl: String
        var asyncJS: Bool?
    }
}

struct MCVideoResult: Codable, Hashable, Identifiable, Sendable {
    let moduleID: String
    let href: String
    var title: String
    var image: String?

    var id: String { "\(moduleID)|\(href)" }
}

struct MCVideoSection: Identifiable, Sendable {
    let id: String
    let title: String
    let items: [MCVideoResult]
}

struct MCVideoDetails: Codable, Hashable, Sendable {
    var description: String?
    var aliases: String?
    var airdate: String?
}

struct MCVideoEpisode: Codable, Hashable, Identifiable, Sendable {
    let href: String
    var number: Double?
    var title: String?

    var id: String { href }
    var label: String {
        let number = number.map { "Episode \($0.formatted(.number.precision(.fractionLength(0...1)).grouping(.never)))" }
        guard let title, !title.isEmpty else { return number ?? "Episode" }
        return number.map { "\($0) · \(title)" } ?? title
    }
}

struct MCVideoStream: Hashable, Identifiable, Sendable {
    let url: URL
    var title: String
    var headers: [String: String] = [:]
    var id: String { "\(title)|\(url.absoluteString)" }
}

struct MCVideoSubtitle: Hashable, Identifiable, Sendable {
    let url: URL
    var title: String
    var id: URL { url }
}

struct MCVideoPlayback: Sendable {
    var streams: [MCVideoStream]
    var subtitles: [MCVideoSubtitle]
}

struct MCVideoProgress: Codable, Hashable, Sendable {
    var position: Double
    var duration: Double
    var updatedAt: Date

    var fraction: Double { duration > 0 ? min(max(position / duration, 0), 1) : 0 }
    /// Credits don't have to be sat through.
    var isFinished: Bool { fraction >= 0.9 }
}

/// A title the user saved or started watching.
struct MCVideoEntry: Codable, Identifiable, Hashable, Sendable {
    var title: MCVideoResult
    var saved = false
    var addedAt = Date()
    var details: MCVideoDetails?
    var episodes: [MCVideoEpisode] = []
    /// By episode address.
    var progress: [String: MCVideoProgress] = [:]
    var lastEpisode: String?
    var lastWatchedAt: Date?
    /// Episodes that turned up since the title was last opened.
    var newEpisodes = 0
    var checkedAt: Date?

    var id: String { title.id }

    /// The episode to carry on with: the last one if unfinished, otherwise the one after it.
    var nextEpisode: MCVideoEpisode? {
        guard let lastEpisode, let index = episodes.firstIndex(where: { $0.href == lastEpisode }) else { return episodes.first }
        guard progress[lastEpisode]?.isFinished == true else { return episodes[index] }
        return episodes.indices.contains(index + 1) ? episodes[index + 1] : nil
    }
}

/// Midoku doesn't list or play anything sexualising minors, whatever a module returns.
enum MCVideoContentPolicy {
    private static let blocked = #/(?i)\b(lolis?|lolicon|lolita|shotas?|shotacon|toddlercon|oppai[\s-]?lolis?|under[\s-]?aged?|pre[\s-]?teens?|minors?[\s-]sexual|child(ren)?[\s-]porn)\b|ロリ|ショタ/#

    static func allows(_ texts: String?...) -> Bool {
        !texts.contains { text in
            // Addresses and slugs separate words with dashes, underscores or escapes.
            guard let text = text.map({ ($0.removingPercentEncoding ?? $0).replacingOccurrences(of: "_", with: " ") }) else { return false }
            return text.firstMatch(of: blocked) != nil
        }
    }
}

enum MCVideoError: LocalizedError {
    case badAddress, notAModule, missingFunction(String), badResult, timedOut, noStream, blocked, moduleMissing, script(String), http(Int)

    var errorDescription: String? {
        switch self {
            case .badAddress: "That isn't a web address."
            case .notAModule: "No module was found at that address. It should be a Sora-format module JSON."
            case .missingFunction(let name): "This module has no “\(name)” function."
            case .badResult: "The module returned something Midoku can't read. It may need an update."
            case .timedOut: "The module took too long to answer."
            case .noStream: "The module found no playable stream for this episode."
            case .blocked: "Midoku doesn't show this title."
            case .moduleMissing: "The module for this title isn't installed or is turned off."
            case .script(let message): message
            case .http(let status): "The server answered with error \(status)."
        }
    }
}
