import SwiftUI

/// What the Watch side of Home shows: rows from modules and search results.
@MainActor
final class MCWatchModel: ObservableObject {
    struct Search: Identifiable {
        enum State { case loading, results([MCVideoResult]), failed(String) }
        let module: MCVideoModule
        var state: State = .loading
        var id: String { module.id }
    }

    @Published var query = ""
    @Published private(set) var searches: [Search] = []
    @Published private(set) var sections: [String: [MCVideoSection]] = [:]
    @Published private(set) var failures: [String: String] = [:]
    @Published private(set) var isLoading = false
    private var searchTask: Task<Void, Never>?
    private var loadedAt: Date?

    private let store = MCVideoStore.shared

    /// Every enabled module's rows. A module that fails keeps what it showed before.
    func load(force: Bool = false) async {
        let modules = store.enabledModules
        let isKnown = modules.allSatisfy { sections[$0.id] != nil || failures[$0.id] != nil }
        guard force || !isKnown || (loadedAt ?? .distantPast) < .now.addingTimeInterval(-30 * 60), !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        await withTaskGroup(of: (String, Result<[MCVideoSection], Error>).self) { group in
            for module in modules {
                group.addTask {
                    do { return (module.id, .success(try await MCVideoStore.shared.runtime(for: module.id).homeSections())) } catch { return (module.id, .failure(error)) }
                }
            }
            for await (id, result) in group {
                guard !Task.isCancelled else { return }
                switch result {
                    case .success(let rows): sections[id] = rows; failures[id] = nil
                    case .failure(let error): failures[id] = error.localizedDescription
                }
            }
        }
        if !Task.isCancelled { loadedAt = .now }
    }

    func search() {
        searchTask?.cancel()
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { searches = []; return }
        let modules = store.enabledModules
        searches = modules.map { Search(module: $0) }
        guard MCVideoContentPolicy.allows(text) else {
            searches = []
            return
        }
        searchTask = Task {
            await withTaskGroup(of: (String, Search.State).self) { group in
                for module in modules {
                    group.addTask {
                        do { return (module.id, .results(try await MCVideoStore.shared.runtime(for: module.id).search(text))) } catch { return (module.id, .failed(error.localizedDescription)) }
                    }
                }
                for await (id, state) in group {
                    guard !Task.isCancelled, let index = searches.firstIndex(where: { $0.id == id }) else { continue }
                    searches[index].state = state
                }
            }
        }
    }

    func clearSearch() {
        searchTask?.cancel()
        searches = []
    }
}

/// The Watch side of Home. Sits inside Home's own scroll view.
struct MCWatchHomeView: View {
    @ObservedObject var model: MCWatchModel
    let openTitle: (MCVideoResult) -> Void
    let play: (MCVideoEntry, MCVideoEpisode) -> Void
    let manageModules: () -> Void
    @ObservedObject private var store = MCVideoStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            if store.enabledModules.isEmpty {
                MDEmpty(
                    systemImage: "play.rectangle",
                    title: store.modules.isEmpty ? "No video modules yet" : "Every module is turned off",
                    detail: Text(store.modules.isEmpty
                        ? "Modules are where videos come from. Add a Sora-format module by its address, or start with the free Internet Archive one."
                        : "Turn one on to browse and search."),
                    action: MDStateAction(label: store.modules.isEmpty ? "Add a module" : "Modules", action: manageModules)
                )
                .padding(.horizontal, 16)
            } else {
                MDSearchField(text: $model.query, prompt: "Search videos", autofocus: false, onSubmit: model.search)
                    .padding(.horizontal, 16)
            }
            if !model.searches.isEmpty {
                ForEach(model.searches) { searchSection($0) }
            } else {
                library
                rows
            }
        }
        .onChange(of: model.query) { _, text in if text.isEmpty { model.clearSearch() } }
        .task(id: store.enabledModules.map { "\($0.id)@\($0.version)" }) {
            await model.load()
            await store.updateModules()
            await store.checkForNewEpisodes()
        }
    }

    @ViewBuilder private var library: some View {
        let watching = Array(store.watching.prefix(20)), saved = store.saved
        if !watching.isEmpty {
            rail("Continue watching", detail: nil) { ForEach(watching) { continueCard($0) } }
        }
        if !saved.isEmpty {
            rail("Saved", detail: "\(saved.count) title\(saved.count == 1 ? "" : "s")") {
                ForEach(saved) { entry in poster(entry.title, badge: entry.newEpisodes) }
            }
        }
    }

    @ViewBuilder private var rows: some View {
        ForEach(store.enabledModules) { module in
            if let sections = model.sections[module.id] {
                ForEach(sections) { section in
                    rail(section.title, detail: module.name) { ForEach(section.items) { poster($0) } }
                }
            } else if let failure = model.failures[module.id] {
                MDEmpty(systemImage: "exclamationmark.triangle", title: "\(module.name) didn't load", detail: Text(failure),
                        action: MDStateAction(label: "Try again") { Task { await model.load(force: true) } }, compact: true)
                    .padding(.horizontal, 16)
            } else if model.isLoading {
                MDLoading(label: "Loading \(module.name)", shape: .rail).padding(.horizontal, 16)
            }
        }
    }

    @ViewBuilder private func searchSection(_ search: MCWatchModel.Search) -> some View {
        switch search.state {
            case .loading:
                MDLoading(label: "Searching \(search.module.name)", shape: .rail).padding(.horizontal, 16)
            case .failed(let reason):
                MDEmpty(systemImage: "exclamationmark.triangle", title: "\(search.module.name) failed", detail: Text(reason), compact: true)
                    .padding(.horizontal, 16)
            case .results(let results):
                if results.isEmpty {
                    MDEmpty(systemImage: "magnifyingglass", title: "Nothing in \(search.module.name)", compact: true).padding(.horizontal, 16)
                } else {
                    rail(search.module.name, detail: "\(results.count) result\(results.count == 1 ? "" : "s")") {
                        ForEach(results) { poster($0) }
                    }
                }
        }
    }

    // MARK: Pieces

    private func rail<Cards: View>(_ title: String, detail: String?, @ViewBuilder cards: () -> Cards) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.mdDisplay(21, weight: .bold)).tracking(-0.3).foregroundStyle(Color.mdText).lineLimit(1)
                if let detail { Text(detail).font(.mdSystem(size: 13)).foregroundStyle(Color.mdText3).lineLimit(1) }
            }
            .padding(.horizontal, 16)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) { cards() }.padding(.horizontal, 16)
            }
        }
    }

    private func poster(_ title: MCVideoResult, badge: Int = 0) -> some View {
        Button { openTitle(title) } label: {
            VStack(alignment: .leading, spacing: 8) {
                MCVideoArtwork(title: title, width: 118, height: 177)
                    .overlay(alignment: .topLeading) {
                        if badge > 0 { MDBadge(text: "\(min(badge, 99)) new").padding(6) }
                    }
                Text(title.title).font(.mdSystem(size: 13, weight: .semibold)).foregroundStyle(Color.mdText)
                    .lineLimit(2).multilineTextAlignment(.leading).frame(width: 118, alignment: .leading)
            }
        }
        .buttonStyle(MDPressScale())
        .accessibilityLabel(badge > 0 ? "\(title.title), \(badge) new" : title.title)
    }

    private func continueCard(_ entry: MCVideoEntry) -> some View {
        let next = entry.nextEpisode
        return Button { if let next { play(entry, next) } else { openTitle(entry.title) } } label: {
            VStack(alignment: .leading, spacing: 8) {
                MCVideoArtwork(title: entry.title, width: 200, height: 113)
                    .overlay {
                        Image(systemName: "play.fill").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 40, height: 40).background(.black.opacity(0.6))
                    }
                    .overlay(alignment: .bottom) {
                        if let next, let progress = entry.progress[next.href], !progress.isFinished { MDProgressBar(fraction: progress.fraction) }
                    }
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title.title).font(.mdSystem(size: 13, weight: .semibold)).foregroundStyle(Color.mdText)
                    Text(next?.label ?? "").font(.mdSystem(size: 11)).foregroundStyle(Color.mdText3)
                }
                .lineLimit(1)
                .frame(width: 200, alignment: .leading)
            }
        }
        .buttonStyle(MDPressScale())
        .contextMenu {
            Button("Open title", systemImage: "info.circle") { openTitle(entry.title) }
            Button("Remove from Continue watching", systemImage: "xmark", role: .destructive) { store.forgetProgress(entry.title) }
        }
        .accessibilityLabel("Continue \(entry.title.title), \(next?.label ?? "")")
    }
}

struct MCVideoArtwork: View {
    let title: MCVideoResult
    let width: CGFloat
    let height: CGFloat

    var body: some View {
        SourceImageView(source: nil, imageUrl: title.image ?? "", width: width, height: height,
                        placeholder: "MidokuCoverPlaceholder", placeholderTitle: title.title)
            .frame(width: width, height: height)
            .clipped()
            .background(Color.mdS2)
    }
}
