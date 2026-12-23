import AidokuRunner
import SwiftUI

/// One title in a feed's timeline.
struct MCFeedItem: Codable, Hashable {
    let sourceKey: String
    let key: String
    var title: String
    var cover: String?
    var authors: [String]?
    var tags: [String]?
    /// Every tab of the feed that has listed it, as `MCFeedTab.id`.
    var tabs: Set<String>
    /// When it last came to the top of one of the tabs; the feed is ordered by it.
    var surfacedAt: Date
    var firstSeenAt: Date
    /// The upload time the extension reported, when it reports one.
    var uploadedAt: Date?

    var id: String { "\(sourceKey)|\(key)" }

    /// When it came out, as far as anyone knows: the reported upload time, or the day an artist shelf
    /// found it. Titles that were already out when the shelf was added have neither.
    var releasedAt: Date? { uploadedAt ?? (firstSeenAt > .distantPast ? firstSeenAt : nil) }

    var manga: AidokuRunner.Manga {
        AidokuRunner.Manga(sourceKey: sourceKey, key: key, title: title, cover: cover, authors: authors, tags: tags)
    }
}

/// A feed shelf's history: titles in the order they turned up, so new arrivals always go to the top
/// and older ones sink, however each extension orders or dates its tabs.
struct MCFeedTimeline: Codable {
    var items: [MCFeedItem] = []
    /// Each tab's titles in the order of its last successful load, by `MCFeedItem.id`.
    var snapshots: [String: [String]] = [:]
    /// Titles surfaced after this are new.
    var seenAt: Date?
    var refreshedAt: Date?
    /// Tabs whose last load failed, with the reason.
    var failures: [String: String] = [:]
    /// Artist shelves: ordered by release instead of by when titles turned up.
    var byRelease: Bool?

    static let maxItems = 600
    static let maxAge: TimeInterval = 45 * 86_400

    /// The date an item is ordered and grouped by.
    func date(of item: MCFeedItem) -> Date {
        byRelease == true ? (item.releasedAt ?? .distantPast) : item.surfacedAt
    }

    func precedes(_ lhs: MCFeedItem, _ rhs: MCFeedItem) -> Bool {
        let left = date(of: lhs), right = date(of: rhs)
        return left != right ? left > right : lhs.surfacedAt > rhs.surfacedAt
    }

    /// Items newest first, a title found in several extensions shown once.
    func ordered(tab: String? = nil) -> [MCFeedItem] {
        var seenTitles = Set<String>()
        return items
            .filter { tab == nil || $0.tabs.contains(tab!) }
            .sorted(by: precedes)
            .filter { item in
                let title = MCFeedShelfQuery.titleKey(item.title)
                return title.isEmpty || seenTitles.insert(title).inserted
            }
    }

    func isNew(_ item: MCFeedItem, since boundary: Date? = nil) -> Bool {
        guard let limit = boundary ?? seenAt else { return false }
        return item.surfacedAt > limit
    }

    /// Adds one refresh. In each tab, titles above the ones it showed last time (its previous top,
    /// or the highest of its previous titles still listed) are new or bumped, and go to the top in
    /// list order, interleaved with the other tabs. Unseen titles further down moved up from
    /// later pages; they stay beside their neighbours. A tab seen for the first time only records
    /// what it lists, so adding a tab doesn't flood the feed with New.
    /// `tabOrder` gives each tab its place when one refresh is merged in several parts (each
    /// extension as it finishes), so titles at the same position still sit in the shelf's tab order.
    mutating func merge(_ results: [(tab: String, entries: [AidokuRunner.Manga])], now: Date = .now, tabOrder: [String: Int] = [:]) {
        var byID: [String: MCFeedItem] = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let boundary = seenAt ?? now
        for (index, result) in results.enumerated() {
            let tabIndex = tabOrder[result.tab] ?? index
            var unique = Set<String>()
            let entries = result.entries.filter { unique.insert("\($0.sourceKey)|\($0.key)").inserted }
            let keys = entries.map { "\($0.sourceKey)|\($0.key)" }
            let previous = snapshots[result.tab]
            let firstLoad = previous == nil
            let headCount: Int
            if let previous, let anchor = previous.first(where: unique.contains), let index = keys.firstIndex(of: anchor) {
                headCount = index
            } else {
                headCount = keys.count
            }
            var above: Date?
            for (position, manga) in entries.enumerated() {
                let id = keys[position]
                // Same positions across tabs sit together, the earlier tab first.
                let offset = TimeInterval(position) + TimeInterval(tabIndex) * 0.001
                let existing = byID[id]
                var item = existing ?? MCFeedItem(
                    sourceKey: manga.sourceKey, key: manga.key, title: manga.title, cover: manga.cover,
                    authors: manga.authors, tags: manga.tags, tabs: [], surfacedAt: now, firstSeenAt: now
                )
                if !manga.title.isEmpty { item.title = manga.title }
                item.cover = manga.cover ?? item.cover
                item.authors = manga.authors ?? item.authors
                item.tags = manga.tags ?? item.tags
                item.uploadedAt = MCFeedShelfQuery.uploadTime(manga, now: now.timeIntervalSince1970).map(Date.init(timeIntervalSince1970:)) ?? item.uploadedAt
                item.tabs.insert(result.tab)
                if firstLoad {
                    // Recorded just below what was already seen, in list order.
                    if existing == nil { item.surfacedAt = min(now, boundary).addingTimeInterval(-1 - offset) }
                } else if position < headCount {
                    item.surfacedAt = now.addingTimeInterval(-offset)
                } else if existing == nil {
                    item.surfacedAt = (above ?? boundary).addingTimeInterval(-0.0005)
                }
                above = item.surfacedAt
                byID[id] = item
            }
            snapshots[result.tab] = keys
        }
        let cutoff = now.addingTimeInterval(-Self.maxAge)
        items = Array(byID.values
            .sorted { $0.surfacedAt > $1.surfacedAt }
            .enumerated()
            .filter { $0.offset < 200 || $0.element.surfacedAt > cutoff }
            .map(\.element)
            .prefix(Self.maxItems))
        refreshedAt = now
        if seenAt == nil { seenAt = now }
    }

    /// Drops tabs the shelf no longer has.
    mutating func keep(tabs: Set<String>) {
        snapshots = snapshots.filter { tabs.contains($0.key) }
        failures = failures.filter { tabs.contains($0.key) }
        items = items.compactMap { item in
            var item = item
            item.tabs.formIntersection(tabs)
            return item.tabs.isEmpty ? nil : item
        }
    }
}

extension MCFeedTab {
    var id: String { "\(sourceKey)|\(listingID)" }
}

/// Feed timelines on disk, one small JSON file per shelf.
enum MCFeedTimelineStore {
    private static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("FeedTimelines", isDirectory: true)
    }

    private static func url(_ id: UUID) -> URL { directory.appendingPathComponent("\(id.uuidString).json") }

    static func load(_ id: UUID) -> MCFeedTimeline? {
        guard let data = try? Data(contentsOf: url(id)) else { return nil }
        return try? JSONDecoder().decode(MCFeedTimeline.self, from: data)
    }

    static func save(_ timeline: MCFeedTimeline, for id: UUID) {
        let target = url(id)
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(timeline) else { return }
            try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: target, options: .atomic)
        }
    }

    static func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: url(id))
    }
}

extension UIViewController {
    /// Opens an extension searching for an artist shelf's artists. Extensions that take one artist at
    /// a time ask which one first.
    func openArtistSearch(_ feed: MCDiscoverFeed, sourceKey: String) {
        guard let source = SourceStore.shared.source(for: sourceKey), let artists = feed.artistNames else { return }
        Task { @MainActor in
            let requests = (try? await MCArtistShelfQuery.requests(for: artists, source: source, batched: false)) ?? []
            func open(_ request: MCArtistShelfQuery.Request?) {
                navigationController?.pushViewController(
                    NewSourceViewController(source: source, searchQuery: request?.query, initialFilters: request?.filters ?? []), animated: true
                )
            }
            guard requests.count > 1 else { return open(requests.first) }
            presentMDActionSheet(title: source.name, rows: requests.map { request in
                MDActionRow(systemImage: "person", title: request.label) { open(request) }
            })
        }
    }
}

/// A feed shelf opened from Home: its whole timeline, filtered by tab, in sections by when titles turned up.
final class MCFeedPageController: UIHostingController<AnyView>, MDBarlessScreen {
    init(model: MCDiscoverModel, feedID: UUID) {
        super.init(rootView: AnyView(EmptyView()))
        rootView = AnyView(MCFeedPageView(
            model: model, feedID: feedID,
            onBack: { [weak self] in self?.navigationController?.popViewController(animated: true) },
            openManga: { [weak self] manga in
                guard let self else { return }
                navigationController?.pushViewController(
                    MangaViewController(source: SourceStore.shared.source(for: manga.sourceKey), manga: manga, parent: self),
                    animated: true
                )
            },
            openTab: { [weak self] tab in
                guard let self, let source = SourceStore.shared.source(for: tab.sourceKey) else { return }
                Task { @MainActor in
                    let index = (try? await source.getListings())?.firstIndex { $0.id == tab.listingID }
                    self.navigationController?.pushViewController(NewSourceViewController(source: source, initialListingIndex: index), animated: true)
                }
            },
            openArtists: { [weak self] feed, sourceKey in self?.openArtistSearch(feed, sourceKey: sourceKey) }
        ).midokuStyle())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

struct MCFeedPageView: View {
    @ObservedObject var model: MCDiscoverModel
    let feedID: UUID
    var onBack: () -> Void
    var openManga: (AidokuRunner.Manga) -> Void
    var openTab: (MCFeedTab) -> Void
    var openArtists: (MCDiscoverFeed, String) -> Void
    @ObservedObject private var sources = SourceStore.shared
    @State private var tabFilter: String?
    @State private var editing = false
    @State private var showOptions = false
    /// What counted as seen when the page opened; titles stay marked New for the whole visit.
    @State private var boundary: Date?

    private static let topID = "feed-top"
    private var feed: MCDiscoverFeed? { model.feed(id: feedID) }
    private var isEverywhere: Bool { feedID == MCDiscoverModel.everywhereID }
    private var timeline: MCFeedTimeline { model.timelines[feedID] ?? MCFeedTimeline() }

    private struct Section: Identifiable {
        let id: String
        let title: String
        var items: [MCFeedItem]
    }

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: 0).id(Self.topID)
                MDIconButton(systemImage: "chevron.left", label: "Back", action: onBack)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                if let feed {
                    MDPageHeader(kicker: kicker, title: feed.listingName) {
                        if model.loading.contains(feedID) {
                            MDIconBox(systemImage: "arrow.clockwise").overlay { ZStack { Color.mdS1.padding(1); MDSpinner(size: 14) } }
                        } else {
                            MDIconButton(systemImage: "arrow.clockwise", label: "Refresh") { Task { await prepareAndLoad(force: true) } }
                        }
                        MDIconButton(systemImage: "ellipsis", label: "Feed options") { showOptions = true }
                    }
                    content(feed)
                } else if isEverywhere {
                    if model.preparingEverywhere || !sources.hasLoaded {
                        MDPageHeader(kicker: "Finding each extension's Latest tab", title: "Latest everywhere")
                        MDLoading(label: "Loading", shape: .grid, count: 6).padding(16)
                    } else {
                        MDPageHeader(kicker: "Every extension", title: "Latest everywhere")
                        MDEmpty(systemImage: "puzzlepiece.extension", title: "No Latest tabs",
                                detail: Text(model.everywhereSkipped.isEmpty
                                    ? "Install an extension to follow what's new."
                                    : "None of your extensions has a Latest, Updates, New or Recent tab."),
                                action: MDStateAction(label: "Look again") { Task { await prepareAndLoad(force: true, lookAgain: true) } })
                            .padding(16)
                    }
                } else {
                    MDEmpty(systemImage: "square.grid.3x3", title: "This feed was removed").padding(16)
                }
            }
            .padding(.bottom, 32)
        }
        .background(Color.mdBg)
        // The extension chips sit along the bottom, above the tab bar, within thumb reach.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let feed, feed.timelineTabs.count > 1 { chips(feed) }
        }
        .onChange(of: tabFilter) { _, _ in
            withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(Self.topID, anchor: .top) }
        }
        }
        .refreshable { await prepareAndLoad(force: true) }
        // A feed loading for the first time has nothing new yet: its first titles are only recorded.
        .onAppear { if boundary == nil { boundary = timeline.seenAt ?? .now } }
        .onDisappear { if let feed { model.markSeen(feed) } }
        .mdActionSheet(isPresented: $showOptions, title: feed?.listingName ?? "Feed") { optionRows() }
        .sheet(isPresented: $editing) {
            if let feed { MCDiscoverConfiguration(model: model, editing: feed).presentationDetents([.large]) }
        }
        .task(id: "\(feedID)-\(sources.hasLoaded)") { await prepareAndLoad() }
    }

    /// The built-in feed first finds each extension's Latest tab (`lookAgain` asks every extension
    /// again instead of using the remembered tabs), then loads like any feed.
    private func prepareAndLoad(force: Bool = false, lookAgain: Bool = false) async {
        if isEverywhere {
            let before = model.everywhere?.feedTabs
            await model.prepareEverywhere(force: lookAgain)
            if let feed { await model.load(feed, force: force || feed.feedTabs != before) }
        } else if let feed {
            await model.load(feed, force: force)
        }
    }

    private var kicker: String {
        let ordered = timeline.ordered()
        let total = ordered.count
        let fresh = ordered.filter { timeline.isNew($0, since: boundary) }.count
        var parts = ["\(total) title\(total == 1 ? "" : "s")"]
        if fresh > 0 { parts.append("\(fresh) new") }
        if let refreshed = timeline.refreshedAt {
            parts.append("updated \(refreshed.formatted(.relative(presentation: .named)))")
        }
        return parts.joined(separator: " · ")
    }

    private func tabTitle(_ tab: MCFeedTab, in feed: MCDiscoverFeed) -> String {
        if isEverywhere || feed.isArtists { return sources.source(for: tab.sourceKey)?.name ?? tab.sourceKey }
        guard feed.allSourceKeys.count > 1 else { return tab.listingName }
        return "\(sources.source(for: tab.sourceKey)?.name ?? tab.sourceKey) · \(tab.listingName)"
    }

    private func chips(_ feed: MCDiscoverFeed) -> some View {
        let ordered = timeline.ordered()
        // New counts per tab in one pass instead of re-sorting the timeline for every chip.
        var fresh: [String: Int] = [:]
        for item in ordered where timeline.isNew(item, since: boundary) {
            for tab in item.tabs { fresh[tab, default: 0] += 1 }
        }
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Button { tabFilter = nil } label: {
                        MDChip(title: "All", count: ordered.count, active: tabFilter == nil, large: true)
                    }
                    .id("all")
                    ForEach(feed.timelineTabs, id: \.id) { tab in
                        let count = fresh[tab.id] ?? 0
                        Button {
                            UISelectionFeedbackGenerator().selectionChanged()
                            tabFilter = tabFilter == tab.id ? nil : tab.id
                        } label: {
                            MDChip(title: tabTitle(tab, in: feed), count: count > 0 ? count : nil,
                                   active: tabFilter == tab.id, systemImage: timeline.failures[tab.id] != nil ? "exclamationmark.triangle" : nil, large: true)
                        }
                        .id(tab.id)
                        .accessibilityHint(count > 0 ? "\(count) new" : "")
                    }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .onChange(of: tabFilter) { _, value in
                withAnimation(.snappy(duration: 0.25)) { proxy.scrollTo(value ?? "all", anchor: .center) }
            }
        }
        .background(.ultraThinMaterial)
        .background(Color.mdBg.opacity(0.85))
        .overlay(alignment: .top) { Rectangle().fill(Color.mdLine).frame(height: 1) }
    }

    private func sections(_ items: [MCFeedItem]) -> [Section] {
        let calendar = Calendar.current
        var result: [Section] = []
        func append(_ id: String, _ title: String, _ item: MCFeedItem) {
            if result.last?.id == id { result[result.count - 1].items.append(item) }
            else { result.append(Section(id: id, title: title, items: [item])) }
        }
        let weekAgo = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: .now)) ?? .now
        for item in items {
            let date = timeline.date(of: item)
            // Artist shelves go by release day; new finds are only marked.
            if timeline.byRelease != true, timeline.isNew(item, since: boundary) {
                append("new", "New", item)
            } else if calendar.isDateInToday(date) {
                append("today", "Today", item)
            } else if calendar.isDateInYesterday(date) {
                append("yesterday", "Yesterday", item)
            } else if date >= weekAgo {
                let day = calendar.startOfDay(for: date)
                append("day-\(day.timeIntervalSince1970)", date.formatted(.dateTime.weekday(.wide)), item)
            } else {
                append("earlier", "Earlier", item)
            }
        }
        return result
    }

    @ViewBuilder private func content(_ feed: MCDiscoverFeed) -> some View {
        let items = timeline.ordered(tab: tabFilter)
        let failures = feed.timelineTabs.compactMap { tab in
            timeline.failures[tab.id].map { "\(tabTitle(tab, in: feed)): \(String($0.prefix(120)))" }
        }
        if !failures.isEmpty {
            VStack(spacing: 6) {
                ForEach(failures, id: \.self) { line in
                    MDBanner(systemImage: "exclamationmark.triangle", tone: .error) { Text(line).lineLimit(2) }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
        }
        if items.isEmpty {
            if model.loading.contains(feedID) || timeline.refreshedAt == nil {
                MDLoading(label: "Loading", shape: .grid, count: 6).padding(16)
            } else if let error = model.errors[feedID] {
                MDEmpty(systemImage: "exclamationmark.triangle", title: "Couldn’t load this feed", detail: Text(String(error.prefix(160))),
                        action: MDStateAction(label: "Try again") { Task { await model.load(feed, force: true) } }, tone: .error)
                    .padding(16)
            } else {
                MDEmpty(systemImage: "tray", title: "Nothing here yet", detail: Text(feed.isArtists ? "None of these extensions lists anything by these artists." : "Titles show up here as the tabs list them.")).padding(16)
            }
        } else {
            let columns = Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: feed.columns)
            ForEach(sections(items)) { section in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(section.title).font(.mdDisplay(19, weight: .bold)).foregroundStyle(section.id == "new" ? Color.mdAccent : Color.mdText)
                    Text("\(section.items.count)").font(.mdMono(12, weight: .medium)).foregroundStyle(Color.mdText3)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.top, 26)
                .padding(.bottom, 12)
                LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                    ForEach(section.items, id: \.id) { item in
                        Button { openManga(item.manga) } label: {
                            MCFeedCard(item: item, isNew: timeline.isNew(item, since: boundary), columns: feed.columns,
                                       sourceName: feed.allSourceKeys.count > 1 ? sources.source(for: item.sourceKey)?.name : nil,
                                       source: sources.source(for: item.sourceKey))
                        }
                        .buttonStyle(MDPressScale())
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func optionRows() -> [MDActionRow] {
        guard let feed else { return [] }
        var rows: [MDActionRow] = [
            MDActionRow(systemImage: "checkmark.circle", title: "Mark all as seen") {
                model.markSeen(feed)
                boundary = .now
            }
        ]
        if isEverywhere {
            rows.append(MDActionRow(systemImage: "plus.rectangle.on.rectangle", title: "Add to Home as a shelf",
                                    detail: "An editable Feed shelf with these tabs") { model.saveEverywhereAsShelf() })
            rows.append(MDActionRow(systemImage: "magnifyingglass", title: "Find Latest tabs again",
                                    detail: model.everywhereSkipped.isEmpty ? "After installing or updating extensions"
                                        : "Skipped: \(model.everywhereSkipped.joined(separator: ", "))") {
                Task { await prepareAndLoad(force: true, lookAgain: true) }
            })
        } else {
            rows.append(MDActionRow(systemImage: "pencil", title: "Edit feed", detail: feed.isArtists ? "Name, artists, extensions" : "Name, tabs, extensions, items per row") { editing = true })
        }
        if feed.isArtists {
            for tab in feed.timelineTabs {
                rows.append(MDActionRow(systemImage: "magnifyingglass", title: "Search in \(tabTitle(tab, in: feed))", detail: "Everything by these artists") {
                    openArtists(feed, tab.sourceKey)
                })
            }
        }
        for tab in feed.feedTabs ?? [] {
            rows.append(MDActionRow(systemImage: "puzzlepiece.extension", title: "Open \(tabTitle(tab, in: feed))") { openTab(tab) })
        }
        for count in 2...5 {
            rows.append(MDActionRow(systemImage: feed.columns == count ? "checkmark" : "square.grid.3x3", title: "\(count) per row",
                                    detail: feed.columns == count ? "Current layout" : "Layout", keepsOpen: true) {
                model.setColumns(count, for: feed)
            })
        }
        return rows
    }
}

/// A cover with its title, extension and when it turned up.
struct MCFeedCard: View {
    let item: MCFeedItem
    let isNew: Bool
    let columns: Int
    var sourceName: String?
    var source: AidokuRunner.Source?

    var body: some View {
        // Titles an artist shelf started with may have no known date.
        let date = item.uploadedAt ?? (item.firstSeenAt > .distantPast ? item.surfacedAt : nil)
        let age = date?.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
        let meta = [columns <= 3 ? sourceName : nil, age].compactMap { $0 }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: 4) {
            Color.clear
                .aspectRatio(2 / 3, contentMode: .fit)
                .overlay {
                    GeometryReader { geometry in
                        SourceImageView(source: source, imageUrl: item.cover ?? "",
                                        width: geometry.size.width, height: geometry.size.height,
                                        placeholder: "MidokuCoverPlaceholder", placeholderTitle: item.title)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                    }
                }
                .clipped()
                .overlay(alignment: .topLeading) {
                    if isNew {
                        Text("NEW").font(.mdCaption2.weight(.heavy)).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(Color.accentColor, in: Rectangle())
                            .padding(4)
                    }
                }
            Text(item.title)
                .font(.mdSystem(size: columns <= 2 ? 14 : columns == 3 ? 12 : 11, weight: .semibold))
                .foregroundStyle(Color.mdText)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !meta.isEmpty {
                Text(meta).font(.mdSystem(size: columns <= 3 ? 11 : 10)).foregroundStyle(Color.mdText3).lineLimit(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([isNew ? "New: \(item.title)" : item.title, sourceName, age].compactMap { $0 }.joined(separator: ", "))
    }
}
