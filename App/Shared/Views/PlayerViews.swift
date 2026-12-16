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
    /// 0…1, remembered between films.
    var volume: Float { get }
    var isMuted: Bool { get }
    func setVolume(_ value: Float)
    func toggleMute()
}

/// Volume and mute carry over from one film to the next.
enum PlayerAudioPrefs {
    private static let volumeKey = "player.volume"
    private static let mutedKey = "player.muted"
    static var volume: Float {
        get { UserDefaults.standard.object(forKey: volumeKey) == nil ? 1 : UserDefaults.standard.float(forKey: volumeKey) }
        set { UserDefaults.standard.set(newValue, forKey: volumeKey) }
    }
    static var muted: Bool {
        get { UserDefaults.standard.bool(forKey: mutedKey) }
        set { UserDefaults.standard.set(newValue, forKey: mutedKey) }
    }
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
    /// Name of the AirPlay device when playing on one.
    @Published var externalName = "TV"
    @Published var volume: Float = PlayerAudioPrefs.volume
    @Published var isMuted = PlayerAudioPrefs.muted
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
        self.initialResume = resumeAt
        self.onProgress = onProgress
        self.onFailure = onFailure
        player.allowsExternalPlayback = true
        #if os(iOS)
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        #endif
        player.automaticallyWaitsToMinimizeStalling = true
        player.volume = volume
        player.isMuted = isMuted
        // On this device play from 127.0.0.1: the Wi-Fi address can be blocked by the
        // Mac firewall or iOS Local Network permission, and the player then just stalls.
        // The switch to the Wi-Fi address happens when the AirPlay menu opens (below).
        load(urls.local, at: resumeAt)
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        player.publisher(for: \.timeControlStatus)
            .receive(on: RunLoop.main)
            .sink { [weak self] st in
                DebugLog.log("timeControlStatus \(st.rawValue) reason=\(self?.player.reasonForWaitingToPlay?.rawValue ?? "-")")
                self?.refresh()
            }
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
            .sink { [weak self, weak item] status in
                DebugLog.log("item status \(status.rawValue) \(item?.error.map { "\($0)" } ?? "")")
                guard let self, let item, status == .failed else { return }
                self.itemFailed(item)
            }
            .store(in: &itemBag)
        NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            .receive(on: RunLoop.main)
            .sink { [weak self, weak item] _ in if let item { self?.itemFailed(item) } }
            .store(in: &itemBag)
        currentURL = url
        player.replaceCurrentItem(with: item)
        if let s = seconds, s > 1 {
            player.seek(to: CMTime(seconds: s, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
        }
        player.play()
    }

    private let initialResume: Double?
    private var currentURL: URL?
    private var lastGoodTime: Double?
    private var recoveries: [Date] = []

    /// The item stopped with an error. Before anything played: the Wi-Fi address may be
    /// blocked (Local Network permission), so try 127.0.0.1, then give up on the format.
    /// Mid-film (a Wi-Fi blip, the TV timing out on a slow piece): reopen at the same
    /// spot, up to three times a minute, instead of dropping AirPlay.
    private func itemFailed(_ item: AVPlayerItem) {
        DebugLog.log("itemFailed started=\(startedPlaying) error=\(item.error.map { "\($0)" } ?? "-")")
        // Each failed item is handled once (status and the end-time notice can both fire).
        guard item === player.currentItem else { return }
        if !startedPlaying {
            if usingNetworkURL && !isExternal {
                usingNetworkURL = false
                load(urls.local, at: initialResume)
            } else {
                onFailure()
            }
            return
        }
        recoveries = recoveries.filter { Date().timeIntervalSince($0) < 60 }
        guard recoveries.count < 3, var url = currentURL else { return }
        recoveries.append(Date())
        if usingNetworkURL && !isExternal {
            usingNetworkURL = false
            url = urls.local
        }
        let wasPlaying = wantsPlay
        load(url, at: lastGoodTime)
        if !wasPlaying { player.pause() }
    }

    /// Whether the person wants it playing (paused by them vs. stalled).
    private var wantsPlay = true

    private var preparingAirPlay = false

    /// Called as the AirPlay menu opens, before a TV is picked: moves playback to the
    /// Wi-Fi address (which the TV can reach) while it is still on this device, so the
    /// TV is handed a working URL from the first second. Only if that address answers.
    func prepareForAirPlay() {
        guard !usingNetworkURL, !preparingAirPlay, let network = urls.network else { return }
        preparingAirPlay = true
        Task { [weak self] in
            var req = URLRequest(url: network, timeoutInterval: 2)
            req.httpMethod = "HEAD"
            let ok = ((try? await URLSession.shared.data(for: req))?.1 as? HTTPURLResponse)?.statusCode == 200
            guard let self else { return }
            self.preparingAirPlay = false
            guard ok, !self.usingNetworkURL else { return }
            self.usingNetworkURL = true
            let t = self.player.currentTime().seconds
            let wasPlaying = self.wantsPlay
            self.load(network, at: t.isFinite ? t : nil)
            if !wasPlaying { self.player.pause() }
        }
    }

    private func externalChanged(_ active: Bool) {
        isExternal = active
        #if os(iOS)
        if active, let out = AVAudioSession.sharedInstance().currentRoute.outputs.first(where: { $0.portType == .airPlay }) {
            externalName = out.portName
        }
        #endif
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
        if player.timeControlStatus == .playing {
            startedPlaying = true
            if seconds > 0 { lastGoodTime = seconds }
        }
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
        if player.rate != 0 { player.pause(); wantsPlay = false } else { player.play(); wantsPlay = true }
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

    func setVolume(_ value: Float) {
        volume = max(0, min(1, value))
        player.volume = volume
        if isMuted && volume > 0 { isMuted = false; player.isMuted = false; PlayerAudioPrefs.muted = false }
        PlayerAudioPrefs.volume = volume
    }

    func toggleMute() {
        isMuted.toggle()
        player.isMuted = isMuted
        PlayerAudioPrefs.muted = isMuted
    }

    func teardown() {
        DebugLog.log("native teardown at \(seconds)")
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
    var onWillOpen: () -> Void = {}
    func makeCoordinator() -> AirPlayPickerDelegate { AirPlayPickerDelegate(onWillOpen: onWillOpen) }
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.delegate = context.coordinator
        v.prioritizesVideoDevices = true
        v.tintColor = .white
        v.activeTintColor = UIColor(Theme.accent)
        v.backgroundColor = .clear
        return v
    }
    func updateUIView(_ v: AVRoutePickerView, context: Context) { context.coordinator.onWillOpen = onWillOpen }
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
    var onWillOpen: () -> Void = {}
    func makeCoordinator() -> AirPlayPickerDelegate { AirPlayPickerDelegate(onWillOpen: onWillOpen) }
    func makeNSView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.delegate = context.coordinator
        v.player = player
        v.isRoutePickerButtonBordered = false
        v.setRoutePickerButtonColor(.white, for: .normal)
        v.setRoutePickerButtonColor(NSColor(Theme.accent), for: .active)
        return v
    }
    func updateNSView(_ v: AVRoutePickerView, context: Context) {
        v.player = player
        context.coordinator.onWillOpen = onWillOpen
    }
}
#endif

/// Tells the player the AirPlay menu is opening, so it can get ready for a TV.
final class AirPlayPickerDelegate: NSObject, AVRoutePickerViewDelegate {
    var onWillOpen: () -> Void
    init(onWillOpen: @escaping () -> Void) { self.onWillOpen = onWillOpen }
    func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) { onWillOpen() }
}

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
    @Published var volume: Float = PlayerAudioPrefs.volume
    @Published var isMuted = PlayerAudioPrefs.muted
    /// VLC ignores volume until its audio output exists, so it is applied once playback starts.
    private var audioApplied = false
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
        if !audioApplied && player.isPlaying { audioApplied = true; applyAudio() }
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

    private func applyAudio() {
        // VLC's scale is 0…200 with 100 as the file's own level.
        player.audio?.volume = Int32((volume * 100).rounded())
        player.audio?.isMuted = isMuted
    }

    func setVolume(_ value: Float) {
        volume = max(0, min(1, value))
        if isMuted && volume > 0 { isMuted = false; PlayerAudioPrefs.muted = false }
        PlayerAudioPrefs.volume = volume
        applyAudio()
    }

    func toggleMute() {
        isMuted.toggle()
        PlayerAudioPrefs.muted = isMuted
        applyAudio()
    }

    private var tornDown = false

    /// Saves the position and stops. Safe to call twice (switching players calls it,
    /// then the view's disappearance does), and the second call saves nothing.
    func teardown() {
        guard !tornDown else { return }
        tornDown = true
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

/// Video edge to edge. Controls stay hidden while the film plays; a tap, click or
/// mouse move brings up the bar, which fades out again 2.5 s after the last touch.
/// It stays up while paused, while a slider is being dragged and while `holdControls` is set.
struct PlayerScreen<Controller: PlaybackControlling, Surface: View, Extra: View>: View {
    @ObservedObject var controller: Controller
    let title: String
    let subtitle: String
    let canChooseFile: Bool
    let holdControls: Bool
    let onChooseFile: () -> Void
    let onClose: () -> Void
    let surface: () -> Surface
    /// AirPlay / Picture in Picture buttons, right side of the bar.
    let extraButtons: () -> Extra

    init(controller: Controller, title: String, subtitle: String, canChooseFile: Bool, holdControls: Bool = false,
         onChooseFile: @escaping () -> Void, onClose: @escaping () -> Void,
         @ViewBuilder surface: @escaping () -> Surface, @ViewBuilder extraButtons: @escaping () -> Extra) {
        self.controller = controller
        self.title = title
        self.subtitle = subtitle
        self.canChooseFile = canChooseFile
        self.holdControls = holdControls
        self.onChooseFile = onChooseFile
        self.onClose = onClose
        self.surface = surface
        self.extraButtons = extraButtons
    }

    @State private var visible = false
    @State private var scrubbing: Float?
    @State private var adjustingVolume = false
    @State private var barWidth: CGFloat = 1000
    @State private var hideTask: Task<Void, Never>?
    #if os(macOS)
    @State private var isFullScreen = false
    #endif
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            surface().ignoresSafeArea()
            Color.clear
                .contentShape(Rectangle())
                #if os(macOS)
                .onTapGesture(count: 2) { toggleFullScreen() }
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
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in isFullScreen = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in isFullScreen = false }
        #endif
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(.space) { controller.togglePlay(); show(); return .handled }
        .onKeyPress(.leftArrow) { controller.skip(-10); show(); return .handled }
        .onKeyPress(.rightArrow) { controller.skip(10); show(); return .handled }
        .onKeyPress(.upArrow) { controller.setVolume(controller.volume + 0.1); show(); return .handled }
        .onKeyPress(.downArrow) { controller.setVolume(controller.volume - 0.1); show(); return .handled }
        .onKeyPress(.escape) {
            #if os(macOS)
            if let w = NSApp.keyWindow, w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) } else { onClose() }
            #else
            onClose()
            #endif
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "mM")) { _ in controller.toggleMute(); show(); return .handled }
        #if os(macOS)
        .onKeyPress(characters: CharacterSet(charactersIn: "fF")) { _ in toggleFullScreen(); return .handled }
        #endif
        .onAppear {
            focused = true
            #if os(macOS)
            isFullScreen = NSApp.keyWindow?.styleMask.contains(.fullScreen) ?? false
            NSCursor.setHiddenUntilMouseMoves(true)
            #endif
        }
        .onChange(of: controller.isPlaying) { _, playing in
            if !playing { show(autoHide: false) } else if visible { scheduleHide() }
        }
        .onChange(of: holdControls) { _, hold in
            if hold { show(autoHide: false) } else { scheduleHide() }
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
                LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom).frame(height: 130)
                Spacer()
                LinearGradient(colors: [.clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom).frame(height: 170)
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
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()

                VStack(spacing: 2) {
                    HStack(spacing: 12) {
                        Text(controller.timeText)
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
                        .accessibilityLabel("Playback position")
                        Text(controller.remainingText)
                    }
                    .font(.system(size: 13, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))

                    // Narrow screens (iPhone portrait) keep mute and use the hardware buttons for level.
                    controlRow(showVolumeSlider: barWidth >= 560)
                        .background(GeometryReader { g in
                            Color.clear
                                .onAppear { barWidth = g.size.width }
                                .onChange(of: g.size.width) { _, w in barWidth = w }
                        })
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 10)
            }
        }
    }

    private func controlRow(showVolumeSlider: Bool) -> some View {
        HStack(spacing: 4) {
            barButton(controller.isPlaying ? "pause.fill" : "play.fill", label: controller.isPlaying ? "Pause" : "Play", size: 22) { controller.togglePlay() }
            barButton("gobackward.10", label: "Back 10 seconds") { controller.skip(-10) }
            barButton("goforward.10", label: "Forward 10 seconds") { controller.skip(10) }
            barButton(speakerIcon, label: controller.isMuted ? "Unmute" : "Mute") { controller.toggleMute() }
                .padding(.leading, 8)
            if showVolumeSlider {
                Slider(value: Binding(get: { Double(controller.isMuted ? 0 : controller.volume) }, set: { controller.setVolume(Float($0)) }), in: 0...1) { editing in
                    adjustingVolume = editing
                    if editing { hideTask?.cancel() } else { scheduleHide() }
                }
                .tint(.white)
                .frame(width: 120)
                .frame(minHeight: 44)
                .opacity(controller.isMuted ? 0.45 : 1)
                .accessibilityLabel("Volume")
                Text("\(Int(((controller.isMuted ? 0 : controller.volume) * 100).rounded()))%")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.7))
                    .frame(width: 40, alignment: .leading)
                    .padding(.leading, 6)
            }
            Spacer(minLength: 8)
            extraButtons()
            if canChooseFile {
                barButton("list.bullet", label: "Choose file") { onChooseFile() }
            }
            #if os(macOS)
            barButton(isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                      label: isFullScreen ? "Exit full screen" : "Full screen") { toggleFullScreen() }
            #endif
        }
    }

    private var speakerIcon: String {
        if controller.isMuted || controller.volume == 0 { return "speaker.slash.fill" }
        if controller.volume < 0.34 { return "speaker.wave.1.fill" }
        if controller.volume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    private func barButton(_ icon: String, label: String, size: CGFloat = 18, action: @escaping () -> Void) -> some View {
        Button {
            action()
            show()
        } label: {
            Image(systemName: icon)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    #if os(macOS)
    private func toggleFullScreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
    }
    #endif

    private func show(autoHide: Bool = true) {
        visible = true
        if autoHide && controller.isPlaying && !holdControls { scheduleHide() } else { hideTask?.cancel() }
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
            guard !Task.isCancelled, controller.isPlaying, scrubbing == nil, !adjustingVolume, !holdControls else { return }
            hide()
        }
    }
}

/// Small icon button that matches the player bar (44 pt target, no background).
struct PlayerBarIcon: View {
    let systemName: String
    let label: String
    var tint: Color = .white
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}
