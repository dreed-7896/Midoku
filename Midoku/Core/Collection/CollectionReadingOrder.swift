import Foundation

extension MCCollectionStore {
    /// The order to read these titles in when they become one: by the part number in their names when they
    /// are parts of one series, else by when their first chapter came out, else by when they were added.
    /// The library lists newest titles first, which is the wrong way round for reading.
    func readingOrder(_ ids: [UUID]) -> [UUID] {
        let selected = Set(ids)
        // The library keeps its entries in the order they were added.
        let entries = library.entries.filter { selected.contains($0.id) }

        let parts = entries.map { MCSeriesPart(title: library.title($0)) }
        if let series = parts.first?.series, !series.isEmpty, parts.allSatisfy({ $0.series == series }) {
            // The first part often carries no number.
            let numbers = parts.map { $0.number ?? 1 }
            if Set(numbers).count == entries.count { return Self.ids(of: entries, orderedBy: numbers) }
        }

        let dates = entries.compactMap { firstRelease(of: $0.id) }
        return dates.count == entries.count ? Self.ids(of: entries, orderedBy: dates) : entries.map(\.id)
    }

    private func firstRelease(of entryID: UUID) -> Date? {
        library.flattenedChapters(entryID: entryID)
            .compactMap { item in item.slot.preferred.flatMap { chapterReleaseDate($0.chapterID) } }
            .min()
    }

    private static func ids<Key: Comparable>(of entries: [MCPersonalEntry], orderedBy keys: [Key]) -> [UUID] {
        let order = entries.indices.sorted { keys[$0] == keys[$1] ? $0 < $1 : keys[$0] < keys[$1] }
        return order.map { entries[$0].id }
    }
}

/// "[Circle] Some Title Ch. 3 [English]" is part 3 of "some title".
struct MCSeriesPart {
    let series: String
    let number: Decimal?

    init(title: String) {
        // Some extensions give the title in two languages, split by a bar.
        let first = MCFeedShelfQuery.plainTitle(title).split(separator: "|").first.map(String.init) ?? title
        let plain = first.replacingOccurrences(of: "[()（）]", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let numbered = MCLibraryState.numberedTitle(from: plain)
        let name = (numbered?.prefix ?? plain).replacingOccurrences(
            of: #"[\s\-–—~:#.,]*\b(chapter|ch|volume|vol|part|pt|episode|ep|season|book|no)?[\s\-–—~:#.,]*$"#,
            with: "", options: [.regularExpression, .caseInsensitive]
        )
        series = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        number = numbered.map { abs($0.number) }
    }
}
