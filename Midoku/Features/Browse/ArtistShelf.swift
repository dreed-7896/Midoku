import AidokuRunner
import Foundation

/// How an artist shelf asks one extension for the artists' newest titles.
///
/// Extensions differ: some take several names in their Artist field separated by `|`, most take one
/// name, some offer artists as a list, and some have no Artist field at all. Names are only joined
/// when the extension says it splits them; otherwise each artist gets a search of their own.
enum MCArtistShelfQuery {
    /// One search: `lookup` names it in the timeline, so its results are compared with its own previous ones.
    struct Request: Sendable {
        let lookup: String
        let label: String
        let query: String?
        let filters: [FilterValue]
        /// Set when the search is plain text: only titles credited to this artist are kept.
        var mustMatch: String?
    }

    private enum Field {
        case joined(id: String)
        case single(id: String)
        case options(id: String, values: [String: String])
        case none
    }

    /// Artists per joined search. nhentai looks up at most 24 new artists per call, so a longer list in
    /// one call would leave the rest out until later refreshes.
    private static let joinedLimit = 20

    /// `batched` splits long joined lists for loading; opening the search in the extension keeps one.
    static func requests(for artists: [String], source: AidokuRunner.Source, batched: Bool = true) async throws -> [Request] {
        let available = try await source.getSearchFilters()
        let field = field(in: available)
        let sort: [FilterValue] = latestSort(in: available).map { [.sort($0)] } ?? []
        func lookup(_ artist: String) -> String { "\(source.key)|artist:\(artist.lowercased())" }
        switch field {
            case .joined(let id):
                let size = batched ? joinedLimit : max(artists.count, 1)
                return stride(from: 0, to: artists.count, by: size).map { start in
                    let names = Array(artists[start..<min(start + size, artists.count)])
                    return Request(lookup: "\(source.key)|artists:\(start)", label: names.joined(separator: ", "), query: nil,
                                   filters: [.text(id: id, value: names.joined(separator: "|"))] + sort)
                }
            case .single(let id):
                return artists.map {
                    Request(lookup: lookup($0), label: $0, query: nil, filters: [.text(id: id, value: $0)] + sort)
                }
            case .options(let id, let values):
                // The site lists its artists; ones it doesn't list have nothing there.
                return artists.compactMap { artist in
                    guard let value = values[normalized(artist)] else { return nil }
                    return Request(lookup: lookup(artist), label: artist, query: nil,
                                   filters: [.multiselect(id: id, included: [value], excluded: [])] + sort)
                }
            case .none:
                return artists.map {
                    Request(lookup: lookup($0), label: $0, query: $0, filters: sort, mustMatch: $0)
                }
        }
    }

    private static func field(in filters: [AidokuRunner.Filter]) -> Field {
        var author: Field?
        for filter in filters {
            let label = "\(filter.id) \(filter.title ?? "")".lowercased()
            let isArtist = label.contains("artist"), isAuthor = label.contains("author") || label.contains("creator")
            guard isArtist || isAuthor else { continue }
            let found: Field
            switch filter.value {
                case .text(let placeholder):
                    found = placeholder?.contains("|") == true ? .joined(id: filter.id) : .single(id: filter.id)
                case .multiselect(let value) where !value.isGenre && !value.options.isEmpty:
                    var values: [String: String] = [:]
                    for (index, option) in value.options.enumerated() {
                        let id = value.ids.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? option
                        values[normalized(option)] = id
                    }
                    found = .options(id: filter.id, values: values)
                default:
                    continue
            }
            if isArtist { return found }
            author = author ?? found
        }
        return author ?? .none
    }

    /// The extension's newest-first order, by the most telling name first.
    private static func latestSort(in filters: [AidokuRunner.Filter]) -> SortFilterValue? {
        let keywords = ["latest", "newest", "date added", "recent", "updated", "release", "new", "date"]
        for filter in filters {
            guard case let .sort(_, options, _) = filter.value else { continue }
            let names = options.map { $0.lowercased() }
            for keyword in keywords {
                if let index = names.firstIndex(where: { $0.contains(keyword) }) {
                    return SortFilterValue(id: filter.id, index: index, ascending: false)
                }
            }
        }
        return nil
    }

    /// Runs one extension's searches one after another, handing over results in small groups so a
    /// shelf with many artists fills in as it goes. One artist failing doesn't lose the others.
    static func load(
        artists: [String], source: AidokuRunner.Source,
        onPart: @MainActor ([(lookup: String, entries: [AidokuRunner.Manga])]) -> Void
    ) async throws {
        let requests = try await MCSourceCallLimiter.shared.run { try await Self.requests(for: artists, source: source) }
        var pending: [(lookup: String, entries: [AidokuRunner.Manga])] = []
        var failed: [String] = []
        var lastError: Error?
        var failuresInARow = 0
        for request in requests {
            do {
                let result = try await MCSourceCallLimiter.shared.run {
                    try await source.getSearchMangaList(query: request.query, page: 1, filters: request.filters)
                }
                var entries = result.entries
                if let artist = request.mustMatch { entries = entries.filter { credits($0, to: artist) } }
                pending.append((request.lookup, entries))
                failuresInARow = 0
            } catch {
                failed.append(request.label)
                lastError = error
                failuresInARow += 1
                // An extension that keeps failing (site down, blocked) isn't asked for every artist.
                if failuresInARow >= 3 { break }
            }
            // Joined searches cover many artists each, so every one is worth showing right away.
            if pending.count >= (request.lookup.contains("|artists:") ? 1 : 4) {
                await onPart(pending)
                pending = []
            }
        }
        if !pending.isEmpty { await onPart(pending) }
        if let lastError {
            if failed.count == requests.count || requests.count == 1 { throw lastError }
            throw MCArtistShelfError.someFailed(failed, reason: lastError.midokuDescription())
        }
    }

    /// Whether a plain-text result is by the artist: in its credits, or in the "[Artist]" part of its title.
    private static func credits(_ manga: AidokuRunner.Manga, to artist: String) -> Bool {
        let name = normalized(artist)
        guard !name.isEmpty else { return false }
        let people = (manga.artists ?? []) + (manga.authors ?? [])
        if people.contains(where: { normalized($0).contains(name) }) { return true }
        return manga.title.matches(of: #/\[([^\]]*)\]/#).contains { normalized(String($0.output.1)).contains(name) }
    }

    static func normalized(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// Names typed or picked, split on `|`, without blanks or repeats.
    static func names(from text: String) -> [String] {
        var seen = Set<String>()
        return text.split(separator: "|")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }
}

enum MCArtistShelfError: LocalizedError {
    case someFailed([String], reason: String)
    var errorDescription: String? {
        switch self {
            case let .someFailed(artists, reason):
                "\(artists.count) artist\(artists.count == 1 ? "" : "s") didn't load (\(artists.prefix(3).joined(separator: ", "))\(artists.count > 3 ? "…" : "")): \(reason)"
        }
    }
}

extension MCFeedTimeline {
    /// Adds one artist search to an artist shelf. These timelines are ordered by release: the upload
    /// time the extension reports, or the day the shelf found the title when it reports none.
    /// Titles a search lists the first time it runs were already out, so they are neither new nor dated.
    mutating func mergeArtists(tab: String, lookup: String, entries: [AidokuRunner.Manga], now: Date = .now) {
        byRelease = true
        let boundary = min(seenAt ?? now, now)
        let previous = snapshots[lookup].map { Set($0) }
        var byID: [String: MCFeedItem] = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var listed: [String] = []
        var unique = Set<String>()
        // Lists are newest first and nhentai only dates its newest entries: one without a date is no
        // newer than the dated one above it.
        var lastDate: Date?
        for manga in entries {
            let id = "\(manga.sourceKey)|\(manga.key)"
            guard unique.insert(id).inserted else { continue }
            let reported = MCFeedShelfQuery.releaseDate(manga, now: now)
            let released = reported ?? byID[id]?.uploadedAt ?? lastDate
            lastDate = released ?? lastDate
            var item: MCFeedItem
            if let existing = byID[id] {
                item = existing
            } else {
                let alreadyOut = previous?.contains(id) ?? true
                // Old work that only now reached the first page isn't news either.
                let old = released.map { now.timeIntervalSince($0) > 7 * 86_400 } ?? false
                let offset = TimeInterval(listed.count) * 0.001
                item = MCFeedItem(
                    sourceKey: manga.sourceKey, key: manga.key, title: manga.title, cover: manga.cover,
                    authors: manga.authors, tags: manga.tags, tabs: [],
                    surfacedAt: alreadyOut || old ? boundary.addingTimeInterval(-1 - offset) : now.addingTimeInterval(-offset),
                    firstSeenAt: alreadyOut ? .distantPast : now
                )
            }
            if !manga.title.isEmpty { item.title = manga.title }
            item.cover = manga.cover ?? item.cover
            item.authors = manga.authors ?? manga.artists ?? item.authors
            item.tags = manga.tags ?? item.tags
            item.uploadedAt = released ?? item.uploadedAt
            item.tabs.insert(tab)
            byID[id] = item
            listed.append(id)
        }
        snapshots[lookup] = listed
        items = Array(byID.values.sorted(by: precedes).prefix(Self.maxItems))
        refreshedAt = now
        if seenAt == nil { seenAt = now }
    }

    /// Titles released today or in the last 24 hours, so last night's releases are still there in the morning.
    func releasedToday(now: Date = .now) -> [MCFeedItem] {
        let start = min(Calendar.current.startOfDay(for: now), now.addingTimeInterval(-86_400))
        return ordered().filter { ($0.releasedAt ?? .distantPast) >= start }
    }
}

extension MCFeedShelfQuery {
    /// When a title came out. Extensions that only know the day report midnight UTC, which is the
    /// evening before in the Americas; those keep their calendar day.
    static func releaseDate(_ manga: AidokuRunner.Manga, now: Date = .now) -> Date? {
        guard let time = uploadTime(manga, now: now.timeIntervalSince1970) else { return nil }
        let date = Date(timeIntervalSince1970: time)
        guard time.truncatingRemainder(dividingBy: 86_400) == 0 else { return min(date, now) }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = .gmt
        var local = Calendar(identifier: .gregorian)
        local.timeZone = .current
        let day = utc.dateComponents([.year, .month, .day], from: date)
        return min(local.date(from: day) ?? date, now)
    }
}

/// Finds which followed artists a title is by. Not every extension credits its results: nhentai's
/// lists only carry them in the title, as "[Circle (Artist)] Title".
enum MCArtistCredits {
    /// Followed names behind each of `items`, by id. Copies of a title in other extensions count too.
    static func match(_ items: [MCFeedItem], in timeline: MCFeedTimeline, to followed: [String]) -> [String: [String]] {
        let names = Dictionary(followed.map { (MCArtistShelfQuery.normalized($0), $0) }, uniquingKeysWith: { first, _ in first })
        var byTitle: [String: [String]] = [:]
        for item in timeline.items {
            let title = MCFeedShelfQuery.titleKey(item.title)
            for name in people(item) {
                guard let artist = names[MCArtistShelfQuery.normalized(name)], byTitle[title]?.contains(artist) != true else { continue }
                byTitle[title, default: []].append(artist)
            }
        }
        var credits: [String: [String]] = [:]
        for item in items { credits[item.id] = byTitle[MCFeedShelfQuery.titleKey(item.title)] }
        return credits
    }

    private static let separators = Set<Character>("()（）,、/&＆|")

    /// Credited names, and the ones inside the title's square brackets.
    private static func people(_ item: MCFeedItem) -> [String] {
        var names = item.authors ?? []
        var inside = false
        var current = ""
        func close() {
            if !current.isEmpty { names.append(current) }
            current = ""
        }
        for character in item.title {
            if character == "[" || character == "［" || character == "【" {
                inside = true
                current = ""
            } else if character == "]" || character == "］" || character == "】" {
                if inside { close() }
                inside = false
            } else if inside {
                if separators.contains(character) { close() } else { current.append(character) }
            }
        }
        return names
    }
}
