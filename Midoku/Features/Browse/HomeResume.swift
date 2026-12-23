import AidokuRunner
import Foundation

/// The title Home offers to pick up again: read last and not finished, in the library or not.
struct MCResumeItem {
    let manga: AidokuRunner.Manga
    /// Set when the title is in the library, which opens it there.
    let entryID: UUID?
    let title: String
    let chapterKey: String
    /// "Page 18 of 42", or what is left to read.
    let detail: String
    /// How far into the chapter reading stopped.
    let fraction: Double?

    /// Older reading is left to History.
    private static let maxAge: TimeInterval = 30 * 86_400

    private struct Row {
        let chapterID: ChapterIdentifier
        let page: Int
        let total: Int
        let completed: Bool
        let manga: AidokuRunner.Manga?
    }

    /// The most recently read title with something left. `known` are Home's own titles, which name
    /// the ones the database has no record of.
    @MainActor static func latest(known: [UUID: [MCFeedItem]]) async -> MCResumeItem? {
        let cutoff = Date().addingTimeInterval(-maxAge)
        let rows: [Row] = await CoreDataManager.shared.container.performBackgroundTask { context in
            var seen = Set<MangaIdentifier>()
            return CoreDataManager.shared.getRecentHistory(limit: 40, offset: 0, context: context).compactMap { history -> Row? in
                let id = history.identifier
                guard (history.dateRead ?? .distantPast) > cutoff, seen.insert(id.mangaIdentifier).inserted else { return nil }
                return Row(chapterID: id, page: Int(history.progress), total: Int(history.total), completed: history.completed,
                           manga: CoreDataManager.shared.getManga(mangaId: id.mangaIdentifier, context: context)?.toNewManga())
            }
        }
        let store = MCCollectionStore.shared
        for row in rows {
            let sourceKey = row.chapterID.sourceKey, mangaKey = row.chapterID.mangaKey
            let unfinished = !row.completed && row.page > 0 && row.total > 1 && row.page < row.total
            let entryID: UUID? = switch store.placement(for: AidokuRunner.Manga(sourceKey: sourceKey, key: mangaKey, title: "")) {
                case .none: nil
                case .topLevel(let id), .nested(let id, _), .linked(let id, _): id
            }
            let left = entryID.map { store.unreadCount(entryID: $0) } ?? 0
            guard unfinished || (row.completed && left > 0) else { continue }
            let listed = known.values.lazy.compactMap { $0.first { $0.sourceKey == sourceKey && $0.key == mangaKey } }.first
            guard let manga = row.manga ?? listed?.manga ?? entryID.map({ _ in AidokuRunner.Manga(sourceKey: sourceKey, key: mangaKey, title: "") }) else { continue }
            let title = entryID.flatMap { store.library.entry($0) }.map { store.library.title($0) } ?? MCFeedShelfQuery.plainTitle(manga.title)
            guard !title.isEmpty else { continue }
            return MCResumeItem(
                manga: manga, entryID: entryID, title: title, chapterKey: row.chapterID.chapterKey,
                detail: unfinished ? "Page \(row.page) of \(row.total)" : "\(left) chapter\(left == 1 ? "" : "s") left",
                fraction: unfinished ? Double(row.page) / Double(row.total) : nil
            )
        }
        return nil
    }
}
