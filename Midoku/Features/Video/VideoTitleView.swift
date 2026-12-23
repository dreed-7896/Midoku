import SwiftUI

/// A video title: what it is and its episodes.
final class MCVideoTitleController: UIHostingController<AnyView>, MDBarlessScreen {
    init(title: MCVideoResult) {
        super.init(rootView: AnyView(EmptyView()))
        rootView = AnyView(MCVideoTitleView(
            result: title,
            onBack: { [weak self] in self?.navigationController?.popViewController(animated: true) },
            play: { [weak self] title, episodes, episode in
                self?.present(MCVideoPlayerController(title: title, episodes: episodes, episode: episode), animated: true)
            }
        ).midokuStyle())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private struct MCVideoTitleView: View {
    let result: MCVideoResult
    let onBack: () -> Void
    let play: (MCVideoResult, [MCVideoEpisode], MCVideoEpisode) -> Void
    @ObservedObject private var store = MCVideoStore.shared
    @State private var details: MCVideoDetails?
    @State private var episodes: [MCVideoEpisode] = []
    @State private var isLoading = false
    @State private var isBlocked = false
    @State private var failure: String?
    @State private var descending = false
    @State private var expanded = false

    private var entry: MCVideoEntry? { store.entries[result.id] }
    private var shownDetails: MCVideoDetails? { details ?? entry?.details }
    private var shownEpisodes: [MCVideoEpisode] { episodes.isEmpty ? entry?.episodes ?? [] : episodes }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                HStack {
                    MDIconButton(systemImage: "chevron.left", label: "Back", action: onBack)
                    Spacer()
                    if !isBlocked {
                        MDIconButton(systemImage: entry?.saved == true ? "bookmark.fill" : "bookmark", label: entry?.saved == true ? "Remove from Saved" : "Save",
                                     active: entry?.saved == true) {
                            store.toggleSaved(result, details: shownDetails, episodes: shownEpisodes)
                        }
                    }
                }
                if isBlocked {
                    MDEmpty(systemImage: "hand.raised", title: "Not available", detail: Text(MCVideoError.blocked.localizedDescription))
                } else {
                    header
                    playButton
                    if let text = shownDetails?.description, !text.isEmpty { summary(text) }
                    episodeSection
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(Color.mdBg)
        .refreshable { await Task { await load() }.value }
        .task { if details == nil { await load() } }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            MCVideoArtwork(title: result, width: 118, height: 177)
            VStack(alignment: .leading, spacing: 8) {
                Text(result.title).font(.mdDisplay(24, weight: .bold)).tracking(-0.4).foregroundStyle(Color.mdText).lineLimit(5).minimumScaleFactor(0.7)
                if let aliases = shownDetails?.aliases, !aliases.isEmpty, aliases != "N/A" {
                    Text(aliases).font(.mdSystem(size: 13)).foregroundStyle(Color.mdText2).lineLimit(2)
                }
                Text([store.module(result.moduleID)?.name, shownDetails?.airdate].compactMap { $0 }.filter { !$0.isEmpty && $0 != "N/A" }.joined(separator: " · "))
                    .font(.mdSystem(size: 13)).foregroundStyle(Color.mdText3).lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Carries on where the user left off, starts over once everything is watched.
    @ViewBuilder private var playButton: some View {
        let all = shownEpisodes
        if let first = all.first {
            let next = entry?.lastEpisode == nil ? first : entry?.nextEpisode ?? first
            let started = entry?.progress[next.href].map { !$0.isFinished } == true
            Button { play(result, all, next) } label: {
                Label(all.count == 1 ? (started ? "Resume" : "Play") : "\(started ? "Resume" : "Play") · \(next.label)", systemImage: "play.fill")
                    .font(.mdSystem(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .foregroundStyle(Color(uiColor: MDColor.onAccent))
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(Color.mdAccent)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MDPressScale())
        }
    }

    private func summary(_ text: String) -> some View {
        Button { expanded.toggle() } label: {
            Text(text).font(.mdSystem(size: 14)).foregroundStyle(Color.mdText2)
                .lineLimit(expanded ? nil : 4).multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var episodeSection: some View {
        let all = shownEpisodes
        if let failure {
            MDEmpty(systemImage: "exclamationmark.triangle", title: "Couldn't load this title", detail: Text(failure),
                    action: MDStateAction(label: "Try again") { Task { await load() } }, compact: !all.isEmpty)
        }
        if !all.isEmpty {
            HStack(spacing: 8) {
                Text("Episodes").font(.mdDisplay(21, weight: .bold)).foregroundStyle(Color.mdText)
                Text("\(all.count)").font(.mdMono(12, weight: .medium)).foregroundStyle(Color.mdText3)
                if isLoading { MDSpinner(size: 12) }
                Spacer()
                MDIconButton(systemImage: "arrow.up.arrow.down", label: descending ? "Oldest first" : "Newest first", active: descending) { descending.toggle() }
            }
            LazyVStack(spacing: 0) {
                ForEach(descending ? all.reversed() : all) { episodeRow($0, all: all) }
            }
            .background(Color.mdS1)
            .overlay(Rectangle().strokeBorder(Color.mdLine, lineWidth: 1))
        } else if isLoading {
            MDLoading(label: "Loading episodes", shape: .rows)
        } else if failure == nil {
            MDEmpty(systemImage: "play.slash", title: "No episodes", detail: Text("The module lists nothing to play for this title."))
        }
    }

    private func episodeRow(_ episode: MCVideoEpisode, all: [MCVideoEpisode]) -> some View {
        let progress = entry?.progress[episode.href], watched = progress?.isFinished == true
        return Button { play(result, all, episode) } label: {
            HStack(spacing: 12) {
                Text(episode.label).font(.mdSystem(size: 15, weight: .medium)).foregroundStyle(watched ? Color.mdText3 : Color.mdText)
                    .lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: watched ? "checkmark" : "play.fill").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.mdText3)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 54)
            .overlay(alignment: .bottom) {
                if let progress, !watched, progress.fraction > 0 { MDProgressBar(fraction: progress.fraction) } else { Rectangle().fill(Color.mdLine).frame(height: 1) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(watched ? "Mark as unwatched" : "Mark as watched", systemImage: watched ? "circle" : "checkmark") {
                store.setWatched(!watched, episodes: [episode], of: result, all: all)
            }
            if let index = all.firstIndex(of: episode), index > 0 {
                Button("Mark all up to here as watched", systemImage: "checkmark.circle") {
                    store.setWatched(true, episodes: Array(all[...index]), of: result, all: all)
                }
            }
        }
        .accessibilityLabel(watched ? "\(episode.label), watched" : episode.label)
    }

    private func load() async {
        guard !isLoading else { return }
        isLoading = true
        failure = nil
        defer { isLoading = false }
        do {
            let runtime = try await store.runtime(for: result.moduleID)
            // Details come first: they decide whether the title is shown at all.
            do {
                details = try await runtime.details(result.href)
            } catch MCVideoError.blocked {
                isBlocked = true
                return
            } catch {
                LogManager.logger.error("Video details failed: \(error.localizedDescription)")
            }
            episodes = try await runtime.episodes(result.href)
            store.remember(result, details: details, episodes: episodes)
        } catch is CancellationError {
        } catch {
            failure = error.localizedDescription
        }
    }
}
