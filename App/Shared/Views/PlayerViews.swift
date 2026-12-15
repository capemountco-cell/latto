import SwiftUI
import AVKit
import Combine
import LattoCore
#if canImport(VLCKitSPM)
import VLCKitSPM
#endif

/// What the full-screen player chrome needs from either engine.
@MainActor
protocol PlaybackControlling: ObservableObject {
    var isPlaying: Bool { get }
    var isBuffering: Bool { get }
    var position: Float { get }
    var timeText: String { get }
    var remainingText: String { get }
    func togglePlay()
    func skip(_ seconds: Double)
    func seek(to fraction: Float)
}

enum TimeFormat {
    static func string(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        let t = Int(s)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

// MARK: AVPlayer (mp4 / mov / m4v / audio, and MKV repackaged as HLS)

@MainActor
final class NativePlayerController: PlaybackControlling {
    let player = AVPlayer()
    @Published var isPlaying = false
    @Published var isBuffering = true
    @Published var position: Float = 0
    @Published var timeText = "0:00"
    @Published var remainingText = "--:--"
    @Published var isExternal = false
    #if os(iOS)
    weak var pip: AVPictureInPictureController?
    #endif

    private let urls: TorrentEngine.StreamURLs
    private var usingNetworkURL = false
    private var timeObserver: Any?
    private var bag = Set<AnyCancellable>()
    private var itemBag = Set<AnyCancellable>()
    private let onProgress: (Double, Double) -> Void
    private let onFailure: () -> Void
    private var lastSaved = Date.distantPast
    private var startedPlaying = false

    init(urls: TorrentEngine.StreamURLs, resumeAt: Double?, onProgress: @escaping (Double, Double) -> Void, onFailure: @escaping () -> Void) {
        self.urls = urls
        self.onProgress = onProgress
        self.onFailure = onFailure
        player.allowsExternalPlayback = true
        #if os(iOS)
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        #endif
        player.automaticallyWaitsToMinimizeStalling = true
        load(urls.local, at: resumeAt)
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        player.publisher(for: \.timeControlStatus)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &bag)
        // AirPlay receivers fetch the stream themselves, so hand them the Wi-Fi address.
        player.publisher(for: \.isExternalPlaybackActive)
            .receive(on: RunLoop.main)
            .sink { [weak self] active in self?.externalChanged(active) }
            .store(in: &bag)
    }

    private func load(_ url: URL, at seconds: Double?) {
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 30
        itemBag.removeAll()
        item.publisher(for: \.status)
            .receive(on: RunLoop.main)
            .sink { [weak self] status in
                guard let self, status == .failed else { return }
                // Only give up on the format if nothing has played yet.
                if !self.startedPlaying { self.onFailure() }
            }
            .store(in: &itemBag)
        player.replaceCurrentItem(with: item)
        if let s = seconds, s > 5 { player.seek(to: CMTime(seconds: s, preferredTimescale: 600)) }
        player.play()
    }

    private func externalChanged(_ active: Bool) {
        isExternal = active
        guard active, !usingNetworkURL, let network = urls.network else { return }
        usingNetworkURL = true
        let t = player.currentTime().seconds
        load(network, at: t.isFinite ? t : nil)
    }

    var seconds: Double {
        let s = player.currentTime().seconds
        return s.isFinite ? s : 0
    }

    var duration: Double {
        let d = player.currentItem?.duration.seconds ?? 0
        return d.isFinite ? d : 0
    }

    private func refresh() {
        isPlaying = player.rate != 0
        isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        if player.timeControlStatus == .playing { startedPlaying = true }
        let d = duration
        position = d > 0 ? Float(seconds / d) : 0
        timeText = TimeFormat.string(seconds)
        remainingText = d > 0 ? "-" + TimeFormat.string(max(0, d - seconds)) : "--:--"
        if Date().timeIntervalSince(lastSaved) > 5, seconds > 0 {
            lastSaved = Date()
            onProgress(seconds, d)
        }
    }

    func togglePlay() {
        if player.rate != 0 { player.pause() } else { player.play() }
        refresh()
    }

    func skip(_ delta: Double) {
        let target = max(0, seconds + delta)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }

    func seek(to fraction: Float) {
        guard duration > 0 else { return }
        player.seek(to: CMTime(seconds: Double(max(0, min(1, fraction))) * duration, preferredTimescale: 600))
    }

    func teardown() {
        onProgress(seconds, duration)
        if let o = timeObserver { player.removeTimeObserver(o) }
        timeObserver = nil
        bag.removeAll()
        itemBag.removeAll()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

/// Plain video layer: no system controls on top.
#if os(iOS)
final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct NativeVideoSurface: UIViewRepresentable {
    let controller: NativePlayerController
    func makeUIView(context: Context) -> PlayerLayerView {
        let v = PlayerLayerView()
        v.backgroundColor = .black
        v.playerLayer.player = controller.player
        v.playerLayer.videoGravity = .resizeAspect
        if AVPictureInPictureController.isPictureInPictureSupported() {
            let pip = AVPictureInPictureController(playerLayer: v.playerLayer)
            pip?.canStartPictureInPictureAutomaticallyFromInline = true
            context.coordinator.pip = pip
            controller.pip = pip
        }
        return v
    }
    func updateUIView(_ v: PlayerLayerView, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var pip: AVPictureInPictureController? }
}

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.prioritizesVideoDevices = true
        v.tintColor = .white
        v.activeTintColor = UIColor(Theme.accent)
        v.backgroundColor = .clear
        return v
    }
    func updateUIView(_ v: AVRoutePickerView, context: Context) {}
}
#else
final class PlayerLayerView: NSView {
    let playerLayer = AVPlayerLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

struct NativeVideoSurface: NSViewRepresentable {
    let controller: NativePlayerController
    func makeNSView(context: Context) -> PlayerLayerView {
        let v = PlayerLayerView()
        v.playerLayer.player = controller.player
        return v
    }
    func updateNSView(_ v: PlayerLayerView, context: Context) {}
}

struct AirPlayButton: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.player = player
        v.isRoutePickerButtonBordered = false
        v.setRoutePickerButtonColor(.white, for: .normal)
        v.setRoutePickerButtonColor(NSColor(Theme.accent), for: .active)
        return v
    }
    func updateNSView(_ v: AVRoutePickerView, context: Context) { v.player = player }
}
#endif

// MARK: VLC (MKV with codecs AVPlayer can't take, AVI, WebM, …)

#if canImport(VLCKitSPM)
@MainActor
final class VLCController: PlaybackControlling {
    let player = VLCMediaPlayer()
    @Published var isPlaying = false
    @Published var position: Float = 0
    @Published var timeText = "0:00"
    @Published var remainingText = "--:--"
    @Published var isBuffering = true
    private var timer: Timer?
    private var resumeAt: Double?
    private var resumed = false
    private let onProgress: (Double, Double) -> Void
    private var lastSaved = Date.distantPast
    /// Whether the person wants it playing (VLC's own state flickers through "buffering").
    private var wantsPlay = true
    private var lastTime: Int32 = -1
    private var lastAdvance = Date()

    init(url: URL, resumeAt: Double?, onProgress: @escaping (Double, Double) -> Void) {
        self.onProgress = onProgress
        self.resumeAt = resumeAt
        let media = VLCMedia(url: url)
        media.addOptions(["network-caching": 3000])
        player.media = media
        player.play()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    var seconds: Double { Double(player.time.intValue) / 1000 }
    var duration: Double { Double(player.media?.length.intValue ?? 0) / 1000 }

    private func refresh() {
        let now = Date()
        let t = player.time.intValue
        if t != lastTime { lastTime = t; lastAdvance = now }
        isPlaying = wantsPlay
        // Stalled only if the clock has really stopped while it should be running.
        isBuffering = wantsPlay && now.timeIntervalSince(lastAdvance) > 1.2
        position = player.position
        timeText = TimeFormat.string(seconds)
        remainingText = duration > 0 ? "-" + TimeFormat.string(max(0, duration - seconds)) : "--:--"
        if !resumed, let r = resumeAt, r > 5, duration > 0, player.isPlaying {
            resumed = true
            player.time = VLCTime(int: Int32(r * 1000))
        }
        if player.state == .ended || player.state == .stopped { wantsPlay = false }
        if now.timeIntervalSince(lastSaved) > 5, seconds > 0 {
            lastSaved = now
            onProgress(seconds, duration)
        }
    }

    func togglePlay() {
        if wantsPlay { player.pause() } else { player.play() }
        wantsPlay.toggle()
        lastAdvance = Date()
        refresh()
    }

    func skip(_ delta: Double) {
        if delta > 0 { player.jumpForward(Int32(delta)) } else { player.jumpBackward(Int32(-delta)) }
        lastAdvance = Date()
    }

    func seek(to fraction: Float) {
        player.position = max(0, min(1, fraction))
        lastAdvance = Date()
    }

    func teardown() {
        onProgress(seconds, duration)
        timer?.invalidate()
        timer = nil
        player.stop()
    }
}

#if os(iOS)
struct VLCSurface: UIViewRepresentable {
    let controller: VLCController
    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .black
        controller.player.drawable = v
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}
#else
struct VLCSurface: NSViewRepresentable {
    let controller: VLCController
    func makeNSView(context: Context) -> VLCVideoView {
        let v = VLCVideoView()
        v.backColor = .black
        controller.player.drawable = v
        return v
    }
    func updateNSView(_ nsView: VLCVideoView, context: Context) {}
}
#endif
#endif

// MARK: Full-screen player screen

/// Video edge to edge. Controls stay hidden until a tap, click or mouse move,
/// then fade out again after a few seconds.
struct PlayerScreen<Controller: PlaybackControlling, Surface: View, Extra: View>: View {
    @ObservedObject var controller: Controller
    let title: String
    let subtitle: String
    let canChooseFile: Bool
    let onChooseFile: () -> Void
    let onClose: () -> Void
    let surface: () -> Surface
    /// AirPlay / Picture in Picture buttons, when the engine supports them.
    let extraButtons: () -> Extra

    init(controller: Controller, title: String, subtitle: String, canChooseFile: Bool,
         onChooseFile: @escaping () -> Void, onClose: @escaping () -> Void,
         @ViewBuilder surface: @escaping () -> Surface, @ViewBuilder extraButtons: @escaping () -> Extra) {
        self.controller = controller
        self.title = title
        self.subtitle = subtitle
        self.canChooseFile = canChooseFile
        self.onChooseFile = onChooseFile
        self.onClose = onClose
        self.surface = surface
        self.extraButtons = extraButtons
    }

    @State private var visible = false
    @State private var scrubbing: Float?
    @State private var hideTask: Task<Void, Never>?
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            surface().ignoresSafeArea()
            Color.clear
                .contentShape(Rectangle())
                #if os(macOS)
                .onTapGesture(count: 2) { NSApp.keyWindow?.toggleFullScreen(nil) }
                #endif
                .onTapGesture { visible ? hide() : show() }
            if controller.isBuffering {
                ProgressView().tint(.white).scaleEffect(1.4).allowsHitTesting(false)
            }
            if visible { chrome.transition(.opacity) }
        }
        .animation(.easeOut(duration: 0.25), value: visible)
        #if os(macOS)
        .onContinuousHover { phase in
            if case .active = phase { show() }
        }
        #endif
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.space) { controller.togglePlay(); show(); return .handled }
        .onKeyPress(.leftArrow) { controller.skip(-10); show(); return .handled }
        .onKeyPress(.rightArrow) { controller.skip(10); show(); return .handled }
        .onKeyPress(.escape) {
            #if os(macOS)
            if let w = NSApp.keyWindow, w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) } else { onClose() }
            #else
            onClose()
            #endif
            return .handled
        }
        #if os(macOS)
        .onKeyPress(characters: CharacterSet(charactersIn: "fF")) { _ in NSApp.keyWindow?.toggleFullScreen(nil); return .handled }
        #endif
        .onAppear {
            focused = true
            #if os(macOS)
            NSCursor.setHiddenUntilMouseMoves(true)
            #endif
        }
        .onChange(of: controller.isPlaying) { _, playing in
            if !playing { show(autoHide: false) } else if visible { scheduleHide() }
        }
        #if os(iOS)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        #endif
    }

    private var chrome: some View {
        ZStack {
            // Soft top and bottom shades keep the controls readable on bright scenes.
            VStack {
                LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom).frame(height: 140)
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom).frame(height: 180)
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)

            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    GlassIconButton(systemName: "xmark", label: "Close player") { onClose() }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                        if !subtitle.isEmpty && subtitle != title {
                            Text(subtitle).font(.system(size: 12)).foregroundStyle(.white.opacity(0.6)).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    extraButtons()
                    if canChooseFile {
                        GlassIconButton(systemName: "list.bullet", label: "Choose file") { onChooseFile() }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()
                HStack(spacing: 40) {
                    roundButton("gobackward.10", label: "Back 10 seconds", size: 56) { controller.skip(-10) }
                    roundButton(controller.isPlaying ? "pause.fill" : "play.fill", label: controller.isPlaying ? "Pause" : "Play", size: 76) { controller.togglePlay() }
                    roundButton("goforward.10", label: "Forward 10 seconds", size: 56) { controller.skip(10) }
                }
                Spacer()

                VStack(spacing: 6) {
                    Slider(value: Binding(get: { Double(scrubbing ?? controller.position) }, set: { scrubbing = Float($0) }), in: 0...1) { editing in
                        if editing {
                            hideTask?.cancel()
                        } else {
                            if let s = scrubbing { controller.seek(to: s) }
                            scrubbing = nil
                            scheduleHide()
                        }
                    }
                    .tint(.white)
                    .frame(minHeight: 44)
                    HStack {
                        Text(controller.timeText)
                        Spacer()
                        Text(controller.remainingText)
                    }
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 16)
            }
        }
    }

    private func roundButton(_ icon: String, label: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button {
            action()
            scheduleHide()
        } label: {
            Image(systemName: icon)
                .font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Color.black.opacity(0.35), in: Circle())
                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func show(autoHide: Bool = true) {
        visible = true
        if autoHide && controller.isPlaying { scheduleHide() } else { hideTask?.cancel() }
    }

    private func hide() {
        hideTask?.cancel()
        visible = false
        #if os(macOS)
        NSCursor.setHiddenUntilMouseMoves(true)
        #endif
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, controller.isPlaying, scrubbing == nil else { return }
            hide()
        }
    }
}
