import SwiftUI
import AVKit
import LattoCore
#if canImport(VLCKitSPM)
import VLCKitSPM
#endif

// MARK: AVPlayer (mp4 / mov / m4v / audio)

final class NativePlayerController: ObservableObject {
    let player: AVPlayer
    private var timeObserver: Any?

    init(url: URL, resumeAt: Double?, onProgress: @escaping (Double, Double) -> Void) {
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 30
        player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        if let r = resumeAt, r > 5 { player.seek(to: CMTime(seconds: r, preferredTimescale: 600)) }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 5, preferredTimescale: 600), queue: .main) { [weak player] t in
            let duration = player?.currentItem?.duration.seconds ?? 0
            onProgress(t.seconds, duration.isFinite ? duration : 0)
        }
        player.play()
    }

    var position: (Double, Double) {
        let d = player.currentItem?.duration.seconds ?? 0
        return (player.currentTime().seconds, d.isFinite ? d : 0)
    }

    func teardown() {
        if let o = timeObserver { player.removeTimeObserver(o) }
        timeObserver = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

#if os(iOS)
struct NativePlayerView: UIViewControllerRepresentable {
    let player: AVPlayer
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.videoGravity = .resizeAspect
        vc.view.backgroundColor = .black
        return vc
    }
    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        if vc.player !== player { vc.player = player }
    }
}
#else
struct NativePlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .floating
        v.allowsPictureInPicturePlayback = true
        v.showsFullScreenToggleButton = true
        return v
    }
    func updateNSView(_ v: AVPlayerView, context: Context) {
        if v.player !== player { v.player = player }
    }
}
#endif

// MARK: VLC (mkv / avi / webm / everything else)

#if canImport(VLCKitSPM)
final class VLCController: ObservableObject {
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

    init(url: URL, resumeAt: Double?, onProgress: @escaping (Double, Double) -> Void) {
        self.onProgress = onProgress
        self.resumeAt = resumeAt
        let media = VLCMedia(url: url)
        media.addOptions(["network-caching": 3000])
        player.media = media
        player.play()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.refresh() }
    }

    var seconds: Double { Double(player.time.intValue) / 1000 }
    var duration: Double { Double(player.media?.length.intValue ?? 0) / 1000 }

    private func refresh() {
        isPlaying = player.isPlaying
        position = player.position
        isBuffering = player.state == .buffering || player.state == .opening
        timeText = Self.format(seconds)
        remainingText = duration > 0 ? "-" + Self.format(max(0, duration - seconds)) : "--:--"
        if !resumed, let r = resumeAt, r > 5, duration > 0, player.isPlaying {
            resumed = true
            player.time = VLCTime(int: Int32(r * 1000))
        }
        if Date().timeIntervalSince(lastSaved) > 5, seconds > 0 {
            lastSaved = Date()
            onProgress(seconds, duration)
        }
    }

    func togglePlay() { player.isPlaying ? player.pause() : player.play() }
    func skip(_ delta: Int32) { delta > 0 ? player.jumpForward(delta) : player.jumpBackward(-delta) }
    func seek(to fraction: Float) { player.position = max(0, min(1, fraction)) }

    func teardown() {
        onProgress(seconds, duration)
        timer?.invalidate()
        timer = nil
        player.stop()
    }

    static func format(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        let t = Int(s)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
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

/// VLC video with large, thumb-friendly controls in the reference's glass style.
struct VLCPlayerView: View {
    @ObservedObject var controller: VLCController
    @State private var controlsVisible = true
    @State private var scrubbing: Float?
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            VLCSurface(controller: controller).ignoresSafeArea()
            Color.clear.contentShape(Rectangle()).onTapGesture { toggleControls() }
            if controller.isBuffering {
                ProgressView().tint(.white).scaleEffect(1.4)
            }
            if controlsVisible {
                VStack {
                    Spacer()
                    HStack(spacing: 36) {
                        roundButton("gobackward.10", label: "Back 10 seconds", size: 56) { controller.skip(-10) }
                        roundButton(controller.isPlaying ? "pause.fill" : "play.fill", label: controller.isPlaying ? "Pause" : "Play", size: 72) { controller.togglePlay() }
                        roundButton("goforward.10", label: "Forward 10 seconds", size: 56) { controller.skip(10) }
                    }
                    Spacer()
                    VStack(spacing: 8) {
                        Slider(value: Binding(get: { Double(scrubbing ?? controller.position) },
                                              set: { scrubbing = Float($0) }),
                               in: 0...1) { editing in
                            if !editing, let s = scrubbing { controller.seek(to: s); scrubbing = nil }
                            scheduleHide()
                        }
                        .tint(.white)
                        .frame(minHeight: 44)
                        HStack {
                            Text(controller.timeText)
                            Spacer()
                            Text(controller.remainingText)
                        }
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .glassPanel(radius: 22)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
                .transition(.opacity)
            }
        }
        .onAppear { scheduleHide() }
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
                .background(Material.ultraThinMaterial.opacity(0.7), in: Circle())
                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func toggleControls() {
        withAnimation(.easeOut(duration: 0.2)) { controlsVisible.toggle() }
        if controlsVisible { scheduleHide() }
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, controller.isPlaying, scrubbing == nil else { return }
            withAnimation(.easeOut(duration: 0.3)) { controlsVisible = false }
        }
    }
}
#endif
