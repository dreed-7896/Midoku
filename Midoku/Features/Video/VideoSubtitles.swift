import Foundation

/// Subtitles from a separate WebVTT or SubRip file.
struct MCVideoCues: Sendable {
    struct Cue: Sendable {
        let start: Double
        let end: Double
        let text: String
    }

    let cues: [Cue]

    static func load(_ url: URL, headers: [String: String]) async throws -> MCVideoCues {
        var request = URLRequest(url: url, timeoutInterval: 30)
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let status = (response as? HTTPURLResponse)?.statusCode, status >= 400 { throw MCVideoError.http(status) }
        let parsed = MCVideoCues(text: String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self))
        guard !parsed.cues.isEmpty else { throw MCVideoError.badResult }
        return parsed
    }

    init(text: String) {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        cues = normalized.components(separatedBy: "\n\n").compactMap { block in
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { return nil }
            let parts = lines[timing].components(separatedBy: "-->")
            // Settings such as "align:start" can follow the end time.
            guard let start = Self.seconds(parts[0]), let end = Self.seconds(parts[1]), end > start else { return nil }
            let content = lines[(timing + 1)...].joined(separator: "\n")
                .replacing(#/<[^>]+>|\{\\[^}]*\}/#, with: "")
                .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&amp;", with: "&")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return content.isEmpty ? nil : Cue(start: start, end: end, text: content)
        }
        .sorted { $0.start < $1.start }
    }

    /// `01:02:03.456`, `02:03.456` or `01:02:03,456`.
    private static func seconds(_ text: String) -> Double? {
        guard let time = text.split(whereSeparator: \.isWhitespace).first else { return nil }
        let parts = time.replacingOccurrences(of: ",", with: ".").split(separator: ":").map { Double($0) }
        guard (2...3).contains(parts.count), !parts.contains(where: { $0 == nil }) else { return nil }
        return parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
    }

    func text(at time: Double) -> String? {
        let active = cues.prefix { $0.start <= time }.suffix(8).filter { $0.end > time }
        return active.isEmpty ? nil : active.map(\.text).joined(separator: "\n")
    }
}
