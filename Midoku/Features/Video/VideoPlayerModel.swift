import AidokuRunner
import AVFoundation
import AVKit
import Combine
import SwiftUI

/// Plays a title's episodes: resolves streams, remembers progress, moves on to the next episode.
@MainActor
final class MCVideoPlayerModel: ObservableObject {
    enum Phase: Equatable { case loading, playing, failed(String) }

    let title: MCVideoResult
    let episodes: [MCVideoEpisode]
    let player = AVPlayer()

    @Published private(set) var episode: MCVideoEpisode
    @Published private(set) var phase: Phase = .loading
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var time: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var streams: [MCVideoStream] = []
    @Published private(set) var stream: MCVideoStream?
    @Published private(set) var subtitles: [MCVideoSubtitle] = []
    @Published private(set) var subtitle: MCVideoSubtitle?
    /// Subtitles and audio tracks inside the stream itself.
    @Published private(set) var embeddedSubtitles: [AVMediaSelectionOption] = []
    @Published private(set) var audioTracks: [AVMediaSelectionOption] = []
    @Published private(set) var embeddedSubtitle: AVMediaSelectionOption?
    @Published private(set) var audioTrack: AVMediaSelectionOption?
    @Published private(set) var caption: String?
    @Published private(set) var notice: String?
    @Published var rate: Float = 1 { didSet { if isPlaying { player.rate = rate }; player.defaultRate = rate } }

    private var cues: MCVideoCues?
    private var loadTask: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var itemObservers: [AnyCancellable] = []
    private var playerObservers: [AnyCancellable] = []
    private var lastSaved: Double = 0
    /// Streams of this episode that didn't play; the next one is tried by itself.
    private var failedStreams = Set<String>()

    init(title: MCVideoResult, episodes: [MCVideoEpisode], episode: MCVideoEpisode) {
        self.title = title
        self.episodes = episodes
        self.episode = episode
        player.allowsExternalPlayback = true
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).sink { [weak self] status in
            self?.isPlaying = status != .paused
            self?.isBuffering = status == .waitingToPlayAtSpecifiedRate
        }
        .store(in: &playerObservers)
    }

    func start() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        UIApplication.shared.isIdleTimerDisabled = true
        load(episode)
    }

    func stop() {
        saveProgress()
        loadTask?.cancel()
        subtitleTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        itemObservers = []
        playerObservers = []
        UIApplication.shared.isIdleTimerDisabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Episodes

    private var index: Int? { episodes.firstIndex { $0.id == episode.id } }
    var nextEpisode: MCVideoEpisode? { index.flatMap { episodes.indices.contains($0 + 1) ? episodes[$0 + 1] : nil } }
    var previousEpisode: MCVideoEpisode? { index.flatMap { $0 > 0 ? episodes[$0 - 1] : nil } }

    func load(_ episode: MCVideoEpisode) {
        saveProgress()
        loadTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        itemObservers = []
        self.episode = episode
        phase = .loading
        time = 0; duration = 0; lastSaved = 0
        streams = []; stream = nil; subtitles = []; failedStreams = []
        clearSubtitles()
        loadTask = Task {
            do {
                let playback = try await MCVideoStore.shared.runtime(for: title.moduleID).playback(episode.href)
                guard !Task.isCancelled else { return }
                streams = playback.streams
                subtitles = playback.subtitles
                await play(playback.streams[0], from: resumePosition)
                if let first = playback.subtitles.first(where: { $0.title.localizedCaseInsensitiveContains("english") }) ?? playback.subtitles.first {
                    select(first)
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed(error.localizedDescription)
            }
        }
    }

    func retry() { load(episode) }

    private var resumePosition: Double {
        guard let progress = MCVideoStore.shared.entries[title.id]?.progress[episode.href], !progress.isFinished, progress.position > 5 else { return 0 }
        return max(0, progress.position - 3)
    }

    // MARK: Streams

    func select(_ stream: MCVideoStream) {
        guard stream != self.stream else { return }
        failedStreams = []
        let position = time
        Task { await play(stream, from: position) }
    }

    private func play(_ stream: MCVideoStream, from position: Double) async {
        self.stream = stream
        phase = .loading
        let request = await AidokuRunner.Source.modify(url: stream.url, request: {
            var request = URLRequest(url: stream.url)
            for (key, value) in stream.headers { request.setValue(value, forHTTPHeaderField: key) }
            return request
        }())
        guard self.stream == stream else { return }
        let asset = AVURLAsset(url: stream.url, options: ["AVURLAssetHTTPHeaderFieldsKey": request.allHTTPHeaderFields ?? [:]])
        let item = AVPlayerItem(asset: asset)
        itemObservers = []
        item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self, weak item] status in
            guard let self, let item, player.currentItem === item else { return }
            switch status {
                case .readyToPlay:
                    phase = .playing
                    if item.duration.seconds.isFinite { duration = item.duration.seconds }
                    if position > 0 { item.seek(to: CMTime(seconds: position, preferredTimescale: 600), completionHandler: nil) }
                    player.playImmediately(atRate: rate)
                    loadTracks(of: item)
                case .failed: failed(stream, item.error)
                default: break
            }
        }
        .store(in: &itemObservers)
        NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.finished() }.store(in: &itemObservers)
        NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .receive(on: DispatchQueue.main).sink { [weak self, weak item] _ in self?.failed(stream, item?.error) }.store(in: &itemObservers)
        player.replaceCurrentItem(with: item)
    }

    private func failed(_ stream: MCVideoStream, _ error: Error?) {
        guard self.stream == stream else { return }
        failedStreams.insert(stream.id)
        LogManager.logger.error("Video stream failed: \(error?.localizedDescription ?? "unknown error")")
        if let other = streams.first(where: { !failedStreams.contains($0.id) }) {
            show("\(stream.title) didn't play. Trying \(other.title).")
            let position = time > 0 ? time : resumePosition
            Task { await play(other, from: position) }
        } else {
            player.pause()
            phase = .failed(error?.localizedDescription ?? "This stream can't be played.")
        }
    }

    private func finished() {
        time = duration
        saveProgress()
        if let nextEpisode { load(nextEpisode) } else { player.pause() }
    }

    private func loadTracks(of item: AVPlayerItem) {
        Task {
            let legible = try? await item.asset.loadMediaSelectionGroup(for: .legible)
            let audible = try? await item.asset.loadMediaSelectionGroup(for: .audible)
            guard player.currentItem === item else { return }
            embeddedSubtitles = legible.map { AVMediaSelectionGroup.mediaSelectionOptions(from: $0.options, withoutMediaCharacteristics: [.containsOnlyForcedSubtitles]) } ?? []
            audioTracks = audible?.options ?? []
            embeddedSubtitle = legible.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
            audioTrack = audible.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
        }
    }

    // MARK: Subtitles and audio

    private func clearSubtitles() {
        subtitleTask?.cancel()
        subtitle = nil; cues = nil; caption = nil
        embeddedSubtitles = []; embeddedSubtitle = nil; audioTracks = []; audioTrack = nil
    }

    func select(_ subtitle: MCVideoSubtitle?) {
        subtitleTask?.cancel()
        self.subtitle = subtitle
        cues = nil; caption = nil
        selectEmbedded(nil)
        guard let subtitle else { return }
        let headers = stream?.headers ?? [:]
        subtitleTask = Task {
            do {
                let loaded = try await MCVideoCues.load(subtitle.url, headers: headers)
                guard !Task.isCancelled else { return }
                cues = loaded
            } catch {
                guard !Task.isCancelled else { return }
                self.subtitle = nil
                show("Couldn't load the \(subtitle.title) subtitles.")
            }
        }
    }

    func selectEmbedded(_ option: AVMediaSelectionOption?) {
        if option != nil { subtitleTask?.cancel(); subtitle = nil; cues = nil; caption = nil }
        embeddedSubtitle = option
        choose(option, for: .legible)
    }

    func selectAudio(_ option: AVMediaSelectionOption) {
        audioTrack = option
        choose(option, for: .audible)
    }

    private func choose(_ option: AVMediaSelectionOption?, for characteristic: AVMediaCharacteristic) {
        guard let item = player.currentItem else { return }
        Task {
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: characteristic) else { return }
            item.select(option, in: group)
        }
    }

    // MARK: Controls

    func togglePlaying() {
        if isPlaying { player.pause(); saveProgress() } else {
            if duration > 0, time >= duration - 0.5 { seek(to: 0) }
            player.playImmediately(atRate: rate)
        }
    }

    func skip(_ seconds: Double) { seek(to: time + seconds) }

    func seek(to target: Double) {
        guard duration > 0 else { return }
        let position = min(max(target, 0), duration)
        time = position
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: CMTime(value: 1, timescale: 2))
    }

    private func tick(_ seconds: Double) {
        guard phase == .playing, seconds.isFinite else { return }
        time = seconds
        if let length = player.currentItem?.duration.seconds, length.isFinite, length > 0, length != duration { duration = length }
        let text = cues?.text(at: seconds)
        if text != caption { caption = text }
        if abs(seconds - lastSaved) >= 10 { saveProgress() }
    }

    func saveProgress() {
        guard phase == .playing, time > 1 else { return }
        lastSaved = time
        MCVideoStore.shared.record(title, episode: episode, episodes: episodes, position: time, duration: duration)
    }

    private func show(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { notice = nil }
        }
    }
}
