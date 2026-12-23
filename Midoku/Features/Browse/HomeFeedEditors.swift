import AidokuRunner
import SwiftUI

/// The right editor for a feed: Home's two have their own, other shelves share one.
struct MCFeedEditor: View {
    let model: MCDiscoverModel
    let feed: MCDiscoverFeed

    var body: some View {
        if feed.id == model.artistFeed?.id {
            MCArtistsEditor(model: model)
        } else if feed.id == model.releaseFeed?.id {
            MCReleasesEditor(model: model)
        } else {
            MCDiscoverConfiguration(model: model, editing: feed).presentationDetents([.large])
        }
    }
}

/// Who Home follows, and the extensions searched for them.
struct MCArtistsEditor: View {
    let model: MCDiscoverModel
    @ObservedObject private var sources = SourceStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var artists: [String]
    @State private var sourceKeys: [String]
    @State private var text = ""
    @State private var library: [String] = []
    @State private var showsAll = false

    private static let collapsedCount = 24

    init(model: MCDiscoverModel) {
        self.model = model
        _artists = State(initialValue: model.artistFeed?.artistNames ?? [])
        _sourceKeys = State(initialValue: model.artistFeed?.allSourceKeys ?? [])
    }

    private var installed: [AidokuRunner.Source] { sources.followable }

    /// Library artists not followed yet, narrowed by what is typed.
    private var suggestions: [String] {
        let followed = Set(artists.map { $0.lowercased() })
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return library.filter { !followed.contains($0.lowercased()) && (typed.isEmpty || $0.localizedCaseInsensitiveContains(typed)) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    group("Search in") {
                        MDFlow {
                            ForEach(installed, id: \.key) { source in
                                let on = sourceKeys.contains(source.key)
                                Button(source.name) { toggle(source.key) }
                                    .buttonStyle(MDFilterChipStyle(state: on ? .on : .off))
                                    .accessibilityAddTraits(on ? .isSelected : [])
                            }
                        }
                        note(installed.isEmpty ? "Install an extension from Sources first." : "Every artist is looked up in each of these. A title found in several shows once.")
                    }
                    group("Add an artist") {
                        HStack(spacing: 10) {
                            Image(systemName: "person.badge.plus").font(.system(size: 15, weight: .medium)).foregroundStyle(Color.mdText3)
                            TextField("Artist name", text: $text)
                                .font(.mdSystem(size: 16)).foregroundStyle(Color.mdText)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .submitLabel(.done)
                                .onSubmit(add)
                            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button("Add", action: add).buttonStyle(MDGhostButtonStyle())
                            }
                        }
                        .padding(.leading, 12)
                        .padding(.trailing, 5)
                        .frame(height: 46)
                        .background(Color.mdS1)
                        .overlay(Rectangle().strokeBorder(Color.mdLine2, lineWidth: 1))
                        note("Use the name the site uses. Paste several separated by |.")
                    }
                    if !artists.isEmpty {
                        group("Following · \(artists.count)") {
                            MDFlow {
                                ForEach(artists, id: \.self) { artist in
                                    Button(artist) { artists.removeAll { $0 == artist } }
                                        .buttonStyle(MDFilterChipStyle(state: .on, trailingSymbol: "xmark"))
                                        .accessibilityLabel("Stop following \(artist)")
                                }
                            }
                        }
                    }
                    let found = suggestions
                    if !found.isEmpty {
                        group("From your library") {
                            MDFlow {
                                ForEach(showsAll ? found : Array(found.prefix(Self.collapsedCount)), id: \.self) { artist in
                                    Button(artist) { follow([artist]) }
                                        .buttonStyle(MDFilterChipStyle(trailingSymbol: "plus"))
                                        .accessibilityLabel("Follow \(artist)")
                                }
                            }
                            if found.count > Self.collapsedCount {
                                Button { showsAll.toggle() } label: {
                                    Text(showsAll ? "Show fewer" : "Show all \(found.count)").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(MDGhostButtonStyle())
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .mdSheet("Your artists", onClose: { dismiss() },
                     primary: MDSheetAction(title: "Save", disabled: artists.isEmpty || sourceKeys.isEmpty) { save() })
        }
        .presentationDetents([.large])
        .midokuAccent()
        .onAppear {
            library = LibraryArtistChips.libraryArtists()
            // With one extension there is nothing to choose.
            if sourceKeys.isEmpty, installed.count == 1 { sourceKeys = installed.map(\.key) }
        }
    }

    private func toggle(_ key: String) {
        if let index = sourceKeys.firstIndex(of: key) { sourceKeys.remove(at: index) } else { sourceKeys.append(key) }
    }

    private func add() {
        follow(MCArtistShelfQuery.names(from: text))
        text = ""
    }

    /// The newest additions come first, where they can be seen landing.
    private func follow(_ names: [String]) {
        let followed = Set(artists.map { $0.lowercased() })
        artists.insert(contentsOf: names.filter { !followed.contains($0.lowercased()) }, at: 0)
    }

    private func save() {
        // A name still in the field counts too.
        add()
        guard let first = sourceKeys.first, !artists.isEmpty else { return }
        let old = model.artistFeed
        var feed = MCDiscoverFeed(
            sourceKey: first, sourceName: sourceKeys.map { sources.source(for: $0)?.name ?? $0 }.joined(separator: " + "),
            listingID: "", listingName: old?.listingName ?? "Your artists",
            artistNames: artists, sourceKeys: sourceKeys, layout: old?.layout, feedColumns: old?.feedColumns
        )
        if let old { feed.id = old.id }
        model.saveHomeFeed(feed)
        dismiss()
    }
}

/// The extensions Home shows new releases from, each through its Latest tab unless another is picked.
struct MCReleasesEditor: View {
    let model: MCDiscoverModel
    @ObservedObject private var sources = SourceStore.shared
    @Environment(\.dismiss) private var dismiss
    /// Extensions in the order picked.
    @State private var picked: [String]
    @State private var tabs: [MCFeedTab]
    @State private var listings: [String: [AidokuRunner.Listing]] = [:]
    @State private var loading = Set<String>()
    @State private var failed = Set<String>()

    init(model: MCDiscoverModel) {
        self.model = model
        _picked = State(initialValue: model.releaseFeed?.allSourceKeys ?? [])
        _tabs = State(initialValue: model.releaseFeed?.feedTabs ?? [])
    }

    private var installed: [AidokuRunner.Source] { sources.followable }

    /// The picked tabs, extension by extension.
    private var pickedTabs: [MCFeedTab] {
        picked.flatMap { key in tabs.filter { $0.sourceKey == key } }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    note("Pick the extensions whose newest titles you want on Home.")
                    if installed.isEmpty {
                        MDEmpty(systemImage: "puzzlepiece.extension", title: "No extensions", detail: Text("Install an extension from Sources first."), compact: true)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(installed.enumerated()), id: \.element.key) { index, source in
                                row(source)
                                    .background(Color.mdS1)
                                    .overlay(alignment: .top) { if index > 0 { Rectangle().fill(Color.mdLine).frame(height: 1) } }
                            }
                        }
                        .overlay(Rectangle().strokeBorder(Color.mdLine, lineWidth: 1))
                        if installed.count > 2 {
                            let all = installed.allSatisfy { picked.contains($0.key) }
                            Button { all ? clear() : pickAll() } label: { Text(all ? "Clear all" : "Pick all").frame(maxWidth: .infinity) }
                                .buttonStyle(MDGhostButtonStyle(small: false))
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
            .mdSheet("New releases", onClose: { dismiss() },
                     primary: MDSheetAction(title: "Save", disabled: pickedTabs.isEmpty || !loading.isEmpty) { save() })
        }
        .presentationDetents([.large])
        .midokuAccent()
        .task { for key in picked { loadListings(key) } }
    }

    private func row(_ source: AidokuRunner.Source) -> some View {
        let key = source.key
        let on = picked.contains(key)
        return VStack(alignment: .leading, spacing: 0) {
            Button { toggle(key) } label: {
                HStack(spacing: 12) {
                    SourceIconView(sourceId: key, imageUrl: source.imageUrl, iconSize: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.name).font(.mdSystem(size: 15, weight: .medium)).foregroundStyle(Color.mdText).lineLimit(1)
                        if let line = detail(key, on: on) {
                            Text(line).font(.mdSystem(size: 12)).foregroundStyle(Color.mdText3).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    if loading.contains(key) { MDLoadingBar(width: 22) }
                    MDCheckBox(state: on ? .on : .off)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(on ? .isSelected : [])
            if on, let listings = listings[key], listings.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(listings, id: \.id) { listing in
                            let chosen = tabs.contains { $0.sourceKey == key && $0.listingID == listing.id }
                            Button(listing.name) { toggle(listing, of: key) }
                                .buttonStyle(MDFilterChipStyle(state: chosen ? .on : .off))
                                .accessibilityAddTraits(chosen ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .padding(.bottom, 12)
            }
        }
    }

    private func detail(_ key: String, on: Bool) -> String? {
        if loading.contains(key) { return "Looking for its newest titles" }
        if failed.contains(key) { return "Its tabs didn’t load. Tap to try again" }
        if let listings = listings[key], listings.isEmpty { return "Has no tabs to follow" }
        guard on else { return nil }
        let names = tabs.filter { $0.sourceKey == key }.map(\.listingName)
        return names.isEmpty ? "Pick a tab" : names.joined(separator: ", ")
    }

    private func toggle(_ key: String) {
        if picked.contains(key) {
            picked.removeAll { $0 == key }
            tabs.removeAll { $0.sourceKey == key }
        } else {
            pick(key)
        }
    }

    private func pick(_ key: String) {
        guard !picked.contains(key) else { return }
        picked.append(key)
        if listings[key] != nil { pickLatestTab(key) } else { loadListings(key) }
    }

    private func pickAll() { for source in installed { pick(source.key) } }

    private func clear() {
        picked = []
        tabs = []
    }

    private func toggle(_ listing: AidokuRunner.Listing, of key: String) {
        if let index = tabs.firstIndex(where: { $0.sourceKey == key && $0.listingID == listing.id }) {
            tabs.remove(at: index)
        } else {
            tabs.append(MCFeedTab(sourceKey: key, listingID: listing.id, listingName: listing.name))
        }
    }

    private func loadListings(_ key: String) {
        guard listings[key] == nil, !loading.contains(key), let source = sources.source(for: key) else { return }
        loading.insert(key)
        failed.remove(key)
        Task { @MainActor in
            defer { loading.remove(key) }
            do {
                listings[key] = try await MCSourceCallLimiter.shared.run { try await source.getListings() }
                pickLatestTab(key)
            } catch {
                // Tabs picked earlier keep working; a new pick needs the list.
                failed.insert(key)
                if !tabs.contains(where: { $0.sourceKey == key }) { picked.removeAll { $0 == key } }
            }
        }
    }

    /// A newly picked extension starts with its Latest tab; without one the user picks.
    private func pickLatestTab(_ key: String) {
        guard picked.contains(key), let found = listings[key], !tabs.contains(where: { $0.sourceKey == key }) else { return }
        if found.isEmpty {
            picked.removeAll { $0 == key }
        } else if let listing = MCFeedShelfQuery.latestListing(found) ?? (found.count == 1 ? found.first : nil) {
            tabs.append(MCFeedTab(sourceKey: key, listingID: listing.id, listingName: listing.name))
        }
    }

    private func save() {
        let chosen = pickedTabs
        guard let first = chosen.first else { return }
        let old = model.releaseFeed
        var seen = Set<String>()
        let names = chosen.map(\.sourceKey).filter { seen.insert($0).inserted }.map { sources.source(for: $0)?.name ?? $0 }
        var feed = MCDiscoverFeed(
            sourceKey: first.sourceKey, sourceName: names.joined(separator: " + "), listingID: "",
            listingName: old?.listingName ?? "New releases", layout: old?.layout, feedTabs: chosen, feedColumns: old?.feedColumns
        )
        if let old { feed.id = old.id }
        model.saveHomeFeed(feed)
        dismiss()
    }
}

private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
    VStack(alignment: .leading, spacing: 10) {
        Text(title).mdLabel()
        content()
    }
}

private func note(_ text: String) -> some View {
    Text(text).font(.mdSystem(size: 12.5)).foregroundStyle(Color.mdText3).fixedSize(horizontal: false, vertical: true)
}

private extension SourceStore {
    /// Enabled extensions Home can follow, by name.
    var followable: [AidokuRunner.Source] {
        sourcesByKey.values
            .filter { !isDisabled(sourceKey: $0.key) && $0.key != LocalSourceRunner.sourceKey }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
