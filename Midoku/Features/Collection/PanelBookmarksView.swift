import SwiftUI

/// Saved pages, grouped by title. Chapter bookmarks live in the chapter list's Bookmarked filter,
/// so this sheet lists bookmarked pages only. Loads inside the presented view instead of capturing
/// the parent's empty state during its first sheet presentation.
struct MCPanelBookmarksView: View {
    let titleKey: String?
    let select: (MCPanelBookmark) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var store = MCCollectionStore.shared
    @State private var bookmarks: [MCPanelBookmark]

    init(titleKey: String? = nil, select: @escaping (MCPanelBookmark) -> Void) {
        self.titleKey = titleKey
        self.select = select
        _bookmarks = State(initialValue: Self.pages(titleKey))
    }

    private static func pages(_ titleKey: String?) -> [MCPanelBookmark] {
        (titleKey.map(MCPanelBookmarks.forTitle) ?? MCPanelBookmarks.all).filter { !$0.isChapter }
    }

    private struct TitleGroup: Identifiable {
        let id: String
        let title: String
        let pages: [MCPanelBookmark]
    }

    private var groups: [TitleGroup] {
        Dictionary(grouping: bookmarks, by: \.titleKey).map { key, pages in
            let title: String
            if let id = UUID(uuidString: key), let entry = store.library.entry(id) {
                title = store.library.title(entry)
            } else if let savedTitle = pages.first?.title {
                title = savedTitle
            } else if let first = pages.first, let manga = store.snapshot.manga.first(where: {
                $0.manga.sourceKey == first.sourceKey && $0.manga.key == first.mangaKey
            }) {
                title = manga.manga.title ?? "Unavailable title"
            } else { title = "Unavailable title" }
            // Reading order inside a title: chapter number, then page.
            let ordered = pages.sorted { lhs, rhs in
                switch (lhs.chapterNumber, rhs.chapterNumber) {
                    case let (a?, b?) where a != b: return a < b
                    case (_?, nil): return true
                    case (nil, _?): return false
                    default: return lhs.chapterKey == rhs.chapterKey ? lhs.page < rhs.page : lhs.chapterTitle.localizedStandardCompare(rhs.chapterTitle) == .orderedAscending
                }
            }
            return TitleGroup(id: key, title: title, pages: ordered)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        let groups = groups
        return NavigationStack {
            List {
                ForEach(groups) { group in
                    Section {
                        ForEach(group.pages) { bookmark in
                            Button {
                                select(bookmark)
                                dismiss()
                            } label: { row(bookmark) }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("Remove bookmark", systemImage: "bookmark.slash", role: .destructive) {
                                    MCPanelBookmarks.remove(bookmark.id)
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button("Remove", systemImage: "bookmark.slash", role: .destructive) {
                                    MCPanelBookmarks.remove(bookmark.id)
                                }
                            }
                        }
                    } header: {
                        if titleKey == nil || groups.count > 1 { Text(group.title) }
                    }
                }
            }
            .overlay {
                if bookmarks.isEmpty {
                    UnavailableView("No page bookmarks yet",
                        systemImage: "bookmark.square", description: Text("Hold a page in the reader or in Panel overview to bookmark it."))
                }
            }
            .mdSheet("Page bookmarks", count: bookmarks.isEmpty ? nil : bookmarks.count, onClose: { dismiss() })
            .onAppear { reload() }
            .onReceive(NotificationCenter.default.publisher(for: MCPanelBookmarks.changed)) { _ in reload() }
        }
        .midokuAccent()
    }

    private func row(_ bookmark: MCPanelBookmark) -> some View {
        HStack(spacing: 12) {
            MCBookmarkThumbnail(data: bookmark.preview)
            VStack(alignment: .leading, spacing: 4) {
                Text("Page \(bookmark.page)").font(.mdHeadline).foregroundStyle(Color.mdText)
                Text(bookmark.chapterTitle).font(.mdSubheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.mdCaption).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func reload() {
        bookmarks = Self.pages(titleKey)
    }
}

/// A bookmarked page's preview in a portrait frame. Ordinary pages fill it; the taller on-screen
/// part of a strip is shown whole rather than cut down to the frame.
struct MCBookmarkThumbnail: View {
    let data: Data?
    var width: CGFloat = 60
    var height: CGFloat = 84
    @State private var image: UIImage?

    var body: some View {
        Color.mdS2
            .frame(width: width, height: height)
            .overlay {
                if let image {
                    let tall = image.size.height / max(1, image.size.width) > height / width * 1.08
                    Image(uiImage: image).resizable()
                        .aspectRatio(contentMode: tall ? .fit : .fill)
                        .frame(width: width, height: height, alignment: .center)
                } else {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
            .clipped()
            .task(id: data) {
                guard let data else { image = nil; return }
                // Decoded off the main thread so long lists scroll smoothly.
                image = await Task.detached(priority: .userInitiated) { UIImage(data: data)?.preparingForDisplay() }.value
            }
    }
}
