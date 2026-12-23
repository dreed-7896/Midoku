import AVFoundation
import AVKit
import SwiftUI

/// Full-screen video player. Rotates freely, so turning the phone fills the screen.
final class MCVideoPlayerController: UIHostingController<AnyView> {
    private let model: MCVideoPlayerModel
    private var backgroundObserver: NSObjectProtocol?

    init(title: MCVideoResult, episodes: [MCVideoEpisode], episode: MCVideoEpisode) {
        model = MCVideoPlayerModel(title: title, episodes: episodes, episode: episode)
        super.init(rootView: AnyView(EmptyView()))
        rootView = AnyView(MCVideoPlayerView(model: model) { [weak self] in self?.dismiss(animated: true) }.midokuStyle())
        modalPresentationStyle = .fullScreen
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .allButUpsideDown }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        model.start()
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.model.saveProgress() } }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed || presentingViewController == nil else { return }
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        backgroundObserver = nil
        model.stop()
    }
}

/// The picture itself, with picture in picture.
private struct MCVideoSurface: UIViewRepresentable {
    let player: AVPlayer
    let fills: Bool
    let pictureInPicture: MCVideoPictureInPicture

    final class LayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.backgroundColor = .black
        view.playerLayer.player = player
        pictureInPicture.attach(to: view.playerLayer)
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        view.playerLayer.videoGravity = fills ? .resizeAspectFill : .resizeAspect
    }
}

@MainActor
private final class MCVideoPictureInPicture: ObservableObject {
    private var controller: AVPictureInPictureController?
    var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    func attach(to layer: AVPlayerLayer) {
        guard isSupported else { return }
        controller = AVPictureInPictureController(playerLayer: layer)
        controller?.canStartPictureInPictureAutomaticallyFromInline = true
    }

    func toggle() {
        guard let controller else { return }
        if controller.isPictureInPictureActive { controller.stopPictureInPicture() } else { controller.startPictureInPicture() }
    }
}

private struct MCRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = MDColor.accent
        view.prioritizesVideoDevices = true
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

private struct MCVideoPlayerView: View {
    @ObservedObject var model: MCVideoPlayerModel
    let close: () -> Void
    @StateObject private var pictureInPicture = MCVideoPictureInPicture()
    @State private var showsControls = true
    @State private var fills = false
    /// The slider's position while it is dragged.
    @State private var scrubbing: Double?
    @State private var hideTask: Task<Void, Never>?
    @State private var showsEpisodes = false

    private static let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    var body: some View {
        ZStack {
            MCVideoSurface(player: model.player, fills: fills, pictureInPicture: pictureInPicture).ignoresSafeArea()
            gestures
            if let caption = model.caption { captionView(caption) }
            if showsControls || model.phase != .playing {
                controls.transition(.opacity)
            }
            if let notice = model.notice {
                Text(notice).font(.mdSystem(size: 13, weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 8).background(.black.opacity(0.75))
                    .frame(maxHeight: .infinity, alignment: .top).padding(.top, 70)
                    .allowsHitTesting(false)
            }
        }
        .background(Color.black)
        .animation(.easeOut(duration: 0.2), value: showsControls)
        .onAppear { scheduleHide() }
        .onChange(of: model.isPlaying) { _, _ in scheduleHide() }
        .sheet(isPresented: $showsEpisodes) { episodeList }
    }

    /// Tap for the controls, double tap a side to skip.
    private var gestures: some View {
        HStack(spacing: 0) {
            ForEach([-10.0, 10.0], id: \.self) { seconds in
                Color.clear.contentShape(Rectangle())
                    .gesture(TapGesture(count: 2).onEnded { model.skip(seconds) }
                        .exclusively(before: TapGesture().onEnded { showsControls.toggle(); scheduleHide() }))
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }

    private func captionView(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .shadow(color: .black, radius: 1).shadow(color: .black, radius: 3)
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, showsControls ? 110 : 24)
            .allowsHitTesting(false)
    }

    private var controls: some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea().allowsHitTesting(false)
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                if model.phase == .playing { bottomBar }
            }
            center
        }
        .foregroundStyle(.white)
        .buttonStyle(MDPressScale())
    }

    private var topBar: some View {
        HStack(spacing: 4) {
            icon("xmark", "Close", action: close)
            VStack(alignment: .leading, spacing: 1) {
                Text(model.title.title).font(.mdSystem(size: 15, weight: .semibold))
                Text(model.episode.label).font(.mdSystem(size: 12)).opacity(0.75)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            MCRoutePicker().frame(width: 40, height: 44).accessibilityLabel("AirPlay")
            if pictureInPicture.isSupported { icon("pip.enter", "Picture in picture") { pictureInPicture.toggle() } }
            icon(fills ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", fills ? "Fit picture" : "Fill screen") { fills.toggle() }
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
    }

    @ViewBuilder private var center: some View {
        switch model.phase {
            case .loading:
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large).tint(.white)
                    Text("Finding a stream…").font(.mdSystem(size: 13)).opacity(0.8)
                }
            case .failed(let reason):
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 30))
                    Text(reason).font(.mdSystem(size: 14)).multilineTextAlignment(.center).lineLimit(5)
                    HStack(spacing: 10) {
                        Button("Try again") { model.retry() }.buttonStyle(MDGhostButtonStyle(small: false))
                        if model.streams.count > 1 { streamMenu { Text("Other stream").padding(10) } }
                    }
                }
                .padding(.horizontal, 40)
                .frame(maxWidth: 460)
            case .playing:
                HStack(spacing: 34) {
                    icon("backward.end.fill", "Previous episode", size: 20, disabled: model.previousEpisode == nil) {
                        if let episode = model.previousEpisode { model.load(episode) }
                    }
                    icon("gobackward.10", "Back 10 seconds", size: 28) { model.skip(-10) }
                    if model.isBuffering {
                        ProgressView().controlSize(.large).tint(.white).frame(width: 60, height: 60)
                    } else {
                        icon(model.isPlaying ? "pause.fill" : "play.fill", model.isPlaying ? "Pause" : "Play", size: 38) { model.togglePlaying() }
                    }
                    icon("goforward.10", "Forward 10 seconds", size: 28) { model.skip(10) }
                    icon("forward.end.fill", "Next episode", size: 20, disabled: model.nextEpisode == nil) {
                        if let episode = model.nextEpisode { model.load(episode) }
                    }
                }
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 2) {
            HStack(spacing: 10) {
                Text(Self.clock(scrubbing ?? model.time))
                Slider(value: Binding(get: { scrubbing ?? model.time }, set: { scrubbing = $0 }), in: 0...max(model.duration, 1)) { editing in
                    if editing {
                        hideTask?.cancel()
                    } else {
                        if let scrubbing { model.seek(to: scrubbing) }
                        scrubbing = nil
                        scheduleHide()
                    }
                }
                .tint(Color.mdAccent)
                .accessibilityLabel("Position")
                Text(Self.clock(model.duration))
            }
            .font(.mdMono(12, weight: .medium))
            HStack(spacing: 4) {
                if model.episodes.count > 1 { icon("list.bullet", "Episodes") { showsEpisodes = true } }
                Spacer(minLength: 0)
                if model.streams.count > 1 { streamMenu { menuIcon("server.rack") }.accessibilityLabel("Stream") }
                if model.audioTracks.count > 1 { audioMenu }
                if !model.subtitles.isEmpty || !model.embeddedSubtitles.isEmpty { subtitleMenu }
                Menu {
                    Picker("Speed", selection: $model.rate) {
                        ForEach(Self.rates, id: \.self) { Text("\($0.formatted())×").tag($0) }
                    }
                } label: { menuIcon("gauge.with.dots.needle.67percent") }
                .accessibilityLabel("Speed")
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    // MARK: Menus

    private func streamMenu<Label: View>(@ViewBuilder label: () -> Label) -> some View {
        Menu {
            ForEach(model.streams) { stream in
                Button { model.select(stream) } label: { choice(stream.title, on: stream == model.stream) }
            }
        } label: { label() }
    }

    private var audioMenu: some View {
        Menu {
            ForEach(Array(model.audioTracks.enumerated()), id: \.offset) { _, option in
                Button { model.selectAudio(option) } label: { choice(option.displayName, on: option == model.audioTrack) }
            }
        } label: { menuIcon("waveform") }
        .accessibilityLabel("Audio")
    }

    private var subtitleMenu: some View {
        Menu {
            Button { model.select(nil as MCVideoSubtitle?) } label: { choice("Off", on: model.subtitle == nil && model.embeddedSubtitle == nil) }
            ForEach(model.subtitles) { subtitle in
                Button { model.select(subtitle) } label: { choice(subtitle.title, on: subtitle == model.subtitle) }
            }
            ForEach(Array(model.embeddedSubtitles.enumerated()), id: \.offset) { _, option in
                Button { model.selectEmbedded(option) } label: { choice(option.displayName, on: option == model.embeddedSubtitle) }
            }
        } label: { menuIcon("captions.bubble") }
        .accessibilityLabel("Subtitles")
    }

    @ViewBuilder private func choice(_ title: String, on: Bool) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
    }

    private func menuIcon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 18, weight: .medium)).foregroundStyle(.white)
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }

    private func icon(_ name: String, _ label: String, size: CGFloat = 18, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button { action(); scheduleHide() } label: {
            Image(systemName: name).font(.system(size: size, weight: .semibold))
                .frame(width: max(44, size + 22), height: max(44, size + 22)).contentShape(Rectangle())
        }
        .disabled(disabled)
        .opacity(disabled ? 0.3 : 1)
        .accessibilityLabel(label)
    }

    private var episodeList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.episodes) { episode in
                        Button {
                            showsEpisodes = false
                            if episode.id != model.episode.id { model.load(episode) }
                        } label: {
                            HStack {
                                Text(episode.label).font(.mdSystem(size: 15, weight: .medium)).lineLimit(2).multilineTextAlignment(.leading)
                                Spacer(minLength: 8)
                                if episode.id == model.episode.id { Image(systemName: "play.fill").font(.system(size: 13)) }
                            }
                            .foregroundStyle(episode.id == model.episode.id ? Color.mdAccent : Color.mdText)
                            .padding(.horizontal, 16).frame(minHeight: 50).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(episode.id)
                    }
                }
            }
            .onAppear { proxy.scrollTo(model.episode.id, anchor: .center) }
        }
        .mdSheet("Episodes", count: model.episodes.count, onClose: { showsEpisodes = false })
        .presentationDetents([.medium, .large])
        .midokuAccent()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, model.isPlaying, scrubbing == nil else { return }
            showsControls = false
        }
    }

    private static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0:00" }
        let total = Int(max(0, seconds))
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}
