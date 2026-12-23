import AidokuRunner
import Combine
import SwiftUI

/// Home: what the followed artists put out, by day, then the newest titles of the extensions picked
/// for it. Any other shelves sit underneath.
struct MCHomeView: View {
    @ObservedObject var model: MCDiscoverModel
    @ObservedObject private var sources = SourceStore.shared
    @State private var collection = MCCollectionStore.shared
    @State private var extensionUpdates = 0
    @State private var resume: MCResumeItem?
    /// The followed artist the first grid is narrowed to.
    @State private var artist: String?
    /// The extension the second grid is narrowed to.
    @State private var sourceKey: String?
    @State private var sheet: Sheet?
    @State private var showOptions = false
    /// When Updates was last opened; newer updates count on the bell, like the web's `seenAt`.
    @AppStorage("Midoku.updatesSeenAt") private var updatesSeenAt: Double = 0

    var openManga: (AidokuRunner.Manga) -> Void = { _ in }
    var openFeed: (MCDiscoverFeed) -> Void = { _ in }
    var openTab: (MCFeedTab) -> Void = { _ in }
    var openArtist: (String) -> Void = { _ in }
    var openUpdates: (UpdatesHistoryView.Page) -> Void = { _ in }
    var openExtensions: () -> Void = {}
    /// Opens the title being read; `true` goes straight to the page it was left on.
    var openResume: (MCResumeItem, Bool) -> Void = { _, _ in }

    private enum Sheet: String, Identifiable {
        case artists, releases, shelves
        var id: String { rawValue }
    }

    init(model: MCDiscoverModel) {
        self.model = model
    }

    private var hasExtensions: Bool {
        sources.sourcesByKey.values.contains { !sources.isDisabled(sourceKey: $0.key) && $0.key != LocalSourceRunner.sourceKey }
    }

    private var newUpdates: Int {
        collection.library.updates.reduce(0) { $0 + ($1.discoveredAt.timeIntervalSince1970 > updatesSeenAt ? 1 : 0) }
    }

    /// Changes when a feed is added or its extensions become available, so it loads then.
    private var loadID: String {
        [model.artistFeed, model.releaseFeed].compactMap { $0 }.map { feed in
            "\(feed.id):\(feed.allSourceKeys.filter { sources.source(for: $0) != nil }.count)"
        }.joined(separator: ",") + "-\(sources.hasLoaded)"
    }

    var body: some View {
        page
            .task(id: loadID) { await model.loadHome() }
            .task(id: "\(sources.hasLoaded)-\(model.loading.isEmpty)") {
                // Once the feeds have loaded, launch work such as the library refresh may start.
                guard sources.hasLoaded, model.loading.isEmpty, !MCStartupGate.isOpen else { return }
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled else { return }
                MCStartupGate.open()
            }
            .task { await loadResume() }
            .onAppear { extensionUpdates = AppSettings.browse.updateCount.get() }
            .onReceive(NotificationCenter.default.publisher(for: .init(AppSettings.browse.updateCount.key)).receive(on: RunLoop.main)) { _ in
                extensionUpdates = AppSettings.browse.updateCount.get()
            }
            .onReceive(Self.historyChanges) { _ in Task { await loadResume() } }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in model.homeLeft() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                model.homeReturned()
                guard sources.hasLoaded else { return }
                Task { await model.refreshStale() }
            }
            .midokuAccent()
    }

    /// Reading posts several of these in a row.
    private static let historyChanges = Publishers.MergeMany(
        [Notification.Name.historySet, .historyAdded, .historyRemoved, .updateHistory].map { NotificationCenter.default.publisher(for: $0) }
    ).debounce(for: .milliseconds(500), scheduler: RunLoop.main)

    private var page: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                header
                if sources.hasLoaded && !hasExtensions {
                    welcome
                } else {
                    if extensionUpdates > 0 { extensionUpdatesBanner }
                    if let resume { resumeBar(resume) }
                    artistSection
                    releaseSection
                    ForEach(Array(model.otherShelves.enumerated()), id: \.element.id) { index, feed in
                        MCDiscoverShelf(feed: feed, index: index, model: model, openManga: openManga, openListing: openFeed)
                            .padding(.top, 36)
                            .task(id: "\(feed.id)-\(sources.hasLoaded)-\(sources.source(for: feed.sourceKey) != nil)") { await model.load(feed) }
                    }
                }
            }
            .padding(.bottom, 32)
            .font(.mdBody)
        }
        .background(Color.mdBg)
        .refreshable {
            // A refresh by hand gives sites that just failed their check another try.
            await CloudflareHandler.shared.resetPauses()
            await model.reload()
        }
        .mdActionSheet(isPresented: $showOptions, title: "Home") { optionRows() }
        .sheet(item: $sheet) { sheet in
            switch sheet {
                case .artists: MCArtistsEditor(model: model)
                case .releases: MCReleasesEditor(model: model)
                case .shelves: MCDiscoverConfiguration(model: model)
            }
        }
    }

    private func loadResume() async {
        resume = await MCResumeItem.latest(known: model.items)
    }

    // MARK: Header

    private var artistItems: [MCFeedItem] { model.artistFeed.flatMap { model.items[$0.id] } ?? [] }

    private var releasedToday: [MCFeedItem] {
        // Newest first: nothing after the first older title is from today.
        Array(artistItems.prefix { item in item.releasedAt.map { Calendar.current.isDateInToday($0) } ?? false })
    }

    private var header: some View {
        let today = releasedToday.count
        let fresh = newUpdates
        return VStack(alignment: .leading, spacing: 6) {
            MDPageHeader(title: today > 0 ? "\(today) new today" : "What’s new") {
                MDIconButton(systemImage: "bell", label: fresh > 0 ? "Chapter updates, \(fresh) new" : "Chapter updates", badge: fresh > 0 ? min(fresh, 99) : nil) {
                    updatesSeenAt = Date.now.timeIntervalSince1970
                    openUpdates(.updates)
                }
                MDIconButton(systemImage: "clock", label: "History") { openUpdates(.history) }
                MDIconButton(systemImage: "ellipsis", label: "Home options") { showOptions = true }
            }
            Text(status(today: today))
                .font(.mdSystem(size: 13))
                .foregroundStyle(Color.mdText3)
                .lineLimit(1)
                .padding(.horizontal, 16)
        }
    }

    private func status(today: Int) -> String {
        let feeds = [model.artistFeed, model.releaseFeed].compactMap { $0 }
        guard !feeds.isEmpty else { return Date.now.formatted(.dateTime.weekday(.wide).day().month(.wide)) }
        var parts: [String] = []
        if model.artistFeed != nil, !artistItems.isEmpty {
            let people = Set(releasedToday.flatMap { model.credits[$0.id] ?? [] }).count
            parts.append(today == 0 ? "Nothing from your artists today"
                : people == 0 ? "From your artists" : "From \(people) artist\(people == 1 ? "" : "s")")
        }
        if feeds.contains(where: { model.loading.contains($0.id) }) {
            parts.append("checking now")
        } else if let checked = feeds.compactMap({ model.timelines[$0.id]?.refreshedAt }).max() {
            let age = Date.now.timeIntervalSince(checked) < 60 ? "just now" : checked.formatted(.relative(presentation: .numeric))
            parts.append("checked \(age)")
        }
        let line = parts.joined(separator: ", ")
        return line.prefix(1).uppercased() + line.dropFirst()
    }

    private func optionRows() -> [MDActionRow] {
        let feeds = [model.artistFeed, model.releaseFeed].compactMap { $0 }
        let fresh = feeds.reduce(0) { $0 + (model.newKeys[$1.id]?.count ?? 0) }
        let artists = model.artistFeed?.artistNames?.count ?? 0
        let picked = (model.releaseFeed?.allSourceKeys ?? []).map { sources.source(for: $0)?.name ?? $0 }
        var rows: [MDActionRow] = [
            MDActionRow(systemImage: "person.2", title: "Your artists", detail: artists > 0 ? "\(artists) followed" : "Choose who to follow") { sheet = .artists },
            MDActionRow(systemImage: "puzzlepiece.extension", title: "New releases from", detail: picked.isEmpty ? "Choose extensions" : picked.joined(separator: ", ")) { sheet = .releases },
            MDActionRow(systemImage: "rectangle.stack", title: "Other shelves", detail: "Add a tab or a saved search below") { sheet = .shelves },
            MDActionRow(systemImage: "checkmark.circle", title: "Mark all as seen", detail: fresh > 0 ? "\(fresh) new" : nil, disabled: fresh == 0) {
                for feed in feeds { model.markSeen(feed) }
            }
        ]
        for count in 2...4 where !feeds.isEmpty {
            let current = feeds.allSatisfy { $0.columns == count }
            rows.append(MDActionRow(systemImage: current ? "checkmark" : "square.grid.3x3", title: "\(count) per row",
                                    detail: current ? "Current layout" : "Layout", keepsOpen: true) {
                for feed in feeds { model.setColumns(count, for: feed) }
            })
        }
        return rows
    }

    // MARK: Resume

    private func resumeBar(_ item: MCResumeItem) -> some View {
        HStack(spacing: 0) {
            Button { openResume(item, false) } label: {
                HStack(spacing: 12) {
                    Group {
                        if let entry = item.entryID.flatMap({ collection.library.entry($0) }) {
                            MCEntryCover(entry: entry)
                        } else {
                            SourceImageView(source: sources.source(for: item.manga.sourceKey), imageUrl: item.manga.cover ?? "", width: 44, height: 62,
                                            placeholder: "MidokuCoverPlaceholder", placeholderTitle: item.title)
                        }
                    }
                    .frame(width: 44, height: 62)
                    .clipped()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.title).font(.mdSystem(size: 14, weight: .semibold)).foregroundStyle(Color.mdText).lineLimit(1)
                        Text(item.detail).font(.mdMono(11.5, weight: .medium)).foregroundStyle(Color.mdText2).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(item.title), \(item.detail)")
            Button { openResume(item, true) } label: {
                Image(systemName: "play.fill").font(.system(size: 17, weight: .bold))
                    .foregroundStyle(Color(uiColor: MDColor.onAccent))
                    .frame(width: 62, height: 62)
                    .background(Color.mdText)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MDPressScale())
            .accessibilityLabel("Resume \(item.title)")
        }
        .background(Color.mdS2)
        .overlay(alignment: .bottomLeading) {
            if let fraction = item.fraction {
                GeometryReader { geometry in
                    Rectangle().fill(Color.mdAccent)
                        .frame(width: max(0, geometry.size.width - 62) * fraction, height: 3)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .allowsHitTesting(false)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 18)
    }

    // MARK: Your artists

    @ViewBuilder private var artistSection: some View {
        if let feed = model.artistFeed {
            let all = artistItems
            let timeline = model.timelines[feed.id] ?? MCFeedTimeline()
            let tiles = artistTiles(all, timeline: timeline)
            // The artist may have been unfollowed, or their titles may have aged out.
            let chosen = tiles.contains { $0.name == artist } ? artist : nil
            sectionHead("Your artists", feed: feed, edit: .artists)
            failures(feed, timeline: timeline)
            if all.isEmpty {
                placeholder(feed, timeline: timeline, empty: "None of these extensions lists anything by your artists.")
            } else {
                if tiles.count > 1 { artistStrip(tiles, followed: feed.artistNames?.count ?? 0, chosen: chosen) }
                let shown = shownArtistItems(all, columns: feed.columns, chosen: chosen)
                ForEach(timeline.sections(shown)) { section in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(section.title).font(.mdSystem(size: 14, weight: .semibold)).foregroundStyle(Color.mdText2)
                        Text("\(section.items.count)").font(.mdMono(12, weight: .medium)).foregroundStyle(Color.mdText3)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 18)
                    .padding(.bottom, 10)
                    grid(section.items, feed: feed, timeline: timeline) { model.credits[$0.id]?.first ?? sources.source(for: $0.sourceKey)?.name }
                }
                HStack(spacing: 10) {
                    if let chosen {
                        moreButton("Everything by \(chosen)") { openArtist(chosen) }
                    } else if all.count > shown.count {
                        moreButton("See all \(all.count)") { openFeed(feed) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 18)
            }
        } else {
            plainHead("Your artists")
            MDEmpty(systemImage: "person.2", title: "Follow artists", detail: Text("Their new work shows here, newest first."),
                    action: MDStateAction(label: "Choose") { sheet = .artists })
                .padding(.horizontal, 16)
        }
    }

    private struct ArtistTile: Identifiable {
        let name: String
        /// Their newest title, for the picture.
        let latest: MCFeedItem
        var today = 0
        var id: String { name }
    }

    /// Followed artists with a known title, the one who released last first.
    private func artistTiles(_ items: [MCFeedItem], timeline: MCFeedTimeline) -> [ArtistTile] {
        var order: [String] = []
        var tiles: [String: ArtistTile] = [:]
        for item in items {
            let today = Calendar.current.isDateInToday(timeline.date(of: item))
            for name in model.credits[item.id] ?? [] {
                if tiles[name] == nil {
                    order.append(name)
                    tiles[name] = ArtistTile(name: name, latest: item)
                }
                if today { tiles[name]?.today += 1 }
            }
        }
        return order.compactMap { tiles[$0] }
    }

    /// Today's and yesterday's releases, filled up with earlier ones when there are few.
    private func shownArtistItems(_ all: [MCFeedItem], columns: Int, chosen: String?) -> [MCFeedItem] {
        if let chosen {
            return Array(all.filter { model.credits[$0.id]?.contains(chosen) == true }.prefix(columns * 4))
        }
        let recent = all.prefix { item in
            item.releasedAt.map { Calendar.current.isDateInToday($0) || Calendar.current.isDateInYesterday($0) } ?? false
        }
        return Array(all.prefix(min(max(recent.count, columns * 2), columns * 8)))
    }

    private func artistStrip(_ tiles: [ArtistTile], followed: Int, chosen: String?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 10) {
                Button { pick(artist: nil) } label: {
                    stripTile(name: "\(followed) artists", selected: chosen == nil) {
                        Text("All").font(.mdSystem(size: 16, weight: .bold))
                            .foregroundStyle(chosen == nil ? Color(uiColor: MDColor.onAccent) : Color.mdText)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(chosen == nil ? Color.mdText : Color.mdS2)
                    }
                }
                .accessibilityLabel("All artists")
                .accessibilityAddTraits(chosen == nil ? .isSelected : [])
                ForEach(tiles.prefix(40)) { tile in
                    Button { pick(artist: chosen == tile.name ? nil : tile.name) } label: {
                        stripTile(name: tile.name, selected: chosen == tile.name) {
                            SourceImageView(source: sources.source(for: tile.latest.sourceKey), imageUrl: tile.latest.cover ?? "", width: 58, height: 58,
                                            placeholder: "MidokuCoverPlaceholder")
                                .frame(width: 58, height: 58)
                                .clipped()
                                .opacity(chosen == nil || chosen == tile.name ? 1 : 0.45)
                                .overlay(alignment: .bottomTrailing) { if tile.today > 0 { MDBadge(text: "\(tile.today)") } }
                        }
                    }
                    .accessibilityLabel(tile.today > 0 ? "\(tile.name), \(tile.today) today" : tile.name)
                    .accessibilityAddTraits(chosen == tile.name ? .isSelected : [])
                }
            }
            .buttonStyle(MDPressScale())
            .padding(.horizontal, 16)
        }
        .padding(.top, 2)
    }

    private func stripTile<Picture: View>(name: String, selected: Bool, @ViewBuilder picture: () -> Picture) -> some View {
        VStack(spacing: 5) {
            picture()
                .frame(width: 58, height: 58)
                .overlay(Rectangle().strokeBorder(selected ? Color.mdText : Color.mdLine, lineWidth: selected ? 2 : 1))
            Text(name)
                .font(.mdSystem(size: 11, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.mdText : Color.mdText3)
                .lineLimit(1)
                .frame(width: 62)
        }
        .contentShape(Rectangle())
    }

    private func pick(artist name: String?) {
        UISelectionFeedbackGenerator().selectionChanged()
        artist = name
    }

    // MARK: New releases

    @ViewBuilder private var releaseSection: some View {
        if let feed = model.releaseFeed {
            let timeline = model.timelines[feed.id] ?? MCFeedTimeline()
            let keys = feed.allSourceKeys
            let chosen = sourceKey.flatMap { keys.contains($0) ? $0 : nil }
            let all = chosen.map { timeline.ordered(source: $0) } ?? model.items[feed.id] ?? []
            sectionHead("New releases", feed: feed, edit: .releases)
            if keys.count > 1 { extensionChips(keys, feed: feed, chosen: chosen) }
            failures(feed, timeline: timeline)
            if all.isEmpty {
                placeholder(feed, timeline: timeline, empty: "Titles show up here as these extensions list them.")
            } else {
                let shown = Array(all.prefix(feed.columns * 8))
                grid(shown, feed: feed, timeline: timeline) { keys.count > 1 && chosen == nil ? sources.source(for: $0.sourceKey)?.name : nil }
                    .padding(.top, 14)
                HStack(spacing: 10) {
                    if all.count > shown.count { moreButton("See all \(all.count)") { openFeed(feed) } }
                    // Extensions list far more than the feed collects; their own page goes on from there.
                    if let key = chosen ?? (keys.count == 1 ? keys.first : nil), let tab = feed.feedTabs?.first(where: { $0.sourceKey == key }) {
                        moreButton("Browse \(sources.source(for: key)?.name ?? key)") { openTab(tab) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 18)
            }
        } else {
            plainHead("New releases")
            MDEmpty(systemImage: "puzzlepiece.extension", title: "Follow extensions", detail: Text("Pick the ones whose newest titles you want here."),
                    action: MDStateAction(label: "Choose") { sheet = .releases })
                .padding(.horizontal, 16)
        }
    }

    private func extensionChips(_ keys: [String], feed: MCDiscoverFeed, chosen: String?) -> some View {
        var fresh: [String: Int] = [:]
        let new = model.newKeys[feed.id] ?? []
        for item in model.items[feed.id] ?? [] where new.contains(item.id) { fresh[item.sourceKey, default: 0] += 1 }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button { pick(sourceKey: nil) } label: { MDChip(title: "All", active: chosen == nil, large: false) }
                    .accessibilityAddTraits(chosen == nil ? .isSelected : [])
                ForEach(keys, id: \.self) { key in
                    let count = fresh[key] ?? 0
                    Button { pick(sourceKey: chosen == key ? nil : key) } label: {
                        MDChip(title: sources.source(for: key)?.name ?? key, count: count > 0 ? count : nil, active: chosen == key, large: false)
                    }
                    .accessibilityHint(count > 0 ? "\(count) new" : "")
                    .accessibilityAddTraits(chosen == key ? .isSelected : [])
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
        }
    }

    private func pick(sourceKey key: String?) {
        UISelectionFeedbackGenerator().selectionChanged()
        sourceKey = key
    }

    // MARK: Shared parts

    /// A section's title, opening its whole timeline, with a way to change what it follows.
    private func sectionHead(_ title: String, feed: MCDiscoverFeed, edit: Sheet) -> some View {
        HStack(spacing: 8) {
            Button { openFeed(feed) } label: {
                HStack(spacing: 7) {
                    Text(title).font(.mdDisplay(23, weight: .bold)).tracking(-0.3).foregroundStyle(Color.mdText).lineLimit(1)
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold)).foregroundStyle(Color.mdText3)
                    if model.loading.contains(feed.id) { MDSpinner(size: 12).padding(.leading, 3) }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), see all")
            Button { sheet = edit } label: {
                Text("Edit").font(.mdSystem(size: 14, weight: .medium)).foregroundStyle(Color.mdText2)
                    .padding(.leading, 12)
                    .frame(height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit \(title.lowercased())")
        }
        .padding(.horizontal, 16)
        .padding(.top, 22)
    }

    private func plainHead(_ title: String) -> some View {
        Text(title).font(.mdDisplay(23, weight: .bold)).tracking(-0.3).foregroundStyle(Color.mdText)
            .padding(.horizontal, 16)
            .padding(.top, 32)
            .padding(.bottom, 6)
    }

    private func grid(_ items: [MCFeedItem], feed: MCDiscoverFeed, timeline: MCFeedTimeline,
                      credit: @escaping (MCFeedItem) -> String?) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top), count: feed.columns), alignment: .leading, spacing: 16) {
            ForEach(items, id: \.id) { item in
                Button { openManga(item.manga) } label: {
                    MCFeedCard(item: item, isNew: timeline.isNew(item), columns: feed.columns, credit: credit(item), source: sources.source(for: item.sourceKey))
                }
                .buttonStyle(MDPressScale())
            }
        }
        .padding(.horizontal, 16)
    }

    private func moreButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).lineLimit(1).frame(maxWidth: .infinity) }
            .buttonStyle(MDGhostButtonStyle(small: false))
    }

    /// Extensions whose last refresh failed; what they found before stays on Home.
    @ViewBuilder private func failures(_ feed: MCDiscoverFeed, timeline: MCFeedTimeline) -> some View {
        let failed = feed.timelineTabs.filter { timeline.failures[$0.id] != nil }
        if !failed.isEmpty, model.items[feed.id]?.isEmpty == false, !model.loading.contains(feed.id) {
            let names = Array(Set(failed.map { sources.source(for: $0.sourceKey)?.name ?? $0.sourceKey })).sorted()
            Button { Task { await model.load(feed, force: true) } } label: {
                MDBanner(systemImage: "exclamationmark.triangle", tone: .error) {
                    Text("\(names.joined(separator: ", ")) didn’t load. Tap to try again.").lineLimit(2)
                }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .accessibilityHint(failed.compactMap { timeline.failures[$0.id] }.first ?? "")
        }
    }

    /// What a section shows before it has any titles.
    @ViewBuilder private func placeholder(_ feed: MCDiscoverFeed, timeline: MCFeedTimeline, empty: String) -> some View {
        Group {
            if let error = model.errors[feed.id], !model.loading.contains(feed.id) {
                MDEmpty(systemImage: "exclamationmark.triangle", title: "Couldn’t load", detail: Text(String(error.prefix(160))),
                        action: MDStateAction(label: "Try again") { Task { await model.load(feed, force: true) } }, tone: .error)
            } else if model.loading.contains(feed.id) || timeline.refreshedAt == nil {
                MDLoading(label: "Loading", shape: .grid, count: 6)
            } else {
                MDEmpty(systemImage: "tray", title: "Nothing here yet", detail: Text(empty))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    // MARK: Extensions

    private var welcome: some View {
        MDEmpty(systemImage: "puzzlepiece.extension", title: "Add your first extension",
                detail: Text("Extensions are where titles come from. Install one, then follow artists and new releases here."),
                action: MDStateAction(label: "Browse", action: openExtensions))
            .padding(.horizontal, 16)
            .padding(.top, 24)
    }

    /// Pending extension updates, one tap from Sources where each is listed.
    private var extensionUpdatesBanner: some View {
        Button(action: openExtensions) {
            HStack(spacing: 12) {
                Image(systemName: "puzzlepiece.extension").font(.system(size: 16, weight: .semibold)).foregroundStyle(Color.mdAccent)
                Text("\(extensionUpdates) extension update\(extensionUpdates == 1 ? "" : "s") available")
                    .font(.mdSystem(size: 14, weight: .semibold)).foregroundStyle(Color.mdText)
                Spacer(minLength: 0)
                Text("Review").font(.mdSystem(size: 13, weight: .semibold)).foregroundStyle(Color.mdAccent)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold)).foregroundStyle(Color.mdAccent)
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            .background(Color.mdAccentSoft)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16)
        .padding(.top, 18)
    }
}
