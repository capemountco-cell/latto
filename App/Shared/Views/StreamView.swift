import SwiftUI
import AVKit
import LattoCore

struct StreamView: View {
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: StreamModel
    @State private var pendingStop: DispatchWorkItem?

    init(request: StreamRequest) {
        _model = StateObject(wrappedValue: StreamModel(request: request))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let urls = model.urls, let file = model.file {
                PlayerContainer(urls: urls, kind: model.playerKind, resumeAt: model.resumePosition, model: model, onClose: close)
                    .id("\(file.index)-\(model.playerKind)")
            } else if let error = model.errorMessage {
                errorState(error)
            } else {
                loadingState
            }
        }
        .onAppear {
            DebugLog.log("StreamView appear")
            pendingStop?.cancel()
            pendingStop = nil
            model.start(library: library)
        }
        .onDisappear {
            // Stop a moment later, not at once: a view that is only being moved
            // (into full screen, or re-laid out) disappears and appears again, and
            // stopping straight away tore the stream down under the player.
            DebugLog.log("StreamView disappear")
            let m = model
            let work = DispatchWorkItem { m.stop() }
            pendingStop = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
        }
        .sheet(isPresented: $model.showFilePicker) {
            if let info = model.info {
                FilePickerSheet(info: info, selected: model.file?.index) { model.choose($0) }
            }
        }
    }

    private func close() {
        DebugLog.log("StreamView close()")
        model.stop()
        dismiss()
    }

    // MARK: Loading

    /// Compact start screen: one ring with the real percentage, a four-step bar
    /// (Peers · Info · Buffer · Play), live peers and speed, and the file being opened.
    private var loadingState: some View {
        ZStack {
            RadialGradient(colors: [Color(red: 0x0E / 255, green: 0x1A / 255, blue: 0x2E / 255), Color(red: 0x05 / 255, green: 0x07 / 255, blue: 0x0C / 255), .black],
                           center: UnitPoint(x: 0.5, y: 0.38), startRadius: 0, endRadius: 560)
                .ignoresSafeArea()
            if let poster = model.posterURL, let u = URL(string: poster) {
                // Drawn in an overlay of a clear view so the poster's own size (a 2:3
                // image filled to the screen height is wider than the phone) can't
                // stretch the layout past the screen edges.
                Color.clear
                    .overlay {
                        AsyncImage(url: u) { phase in
                            if let image = phase.image {
                                image.resizable().scaledToFill().blur(radius: 50).opacity(0.22).scaleEffect(1.2)
                            }
                        }
                    }
                    .clipped()
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            VStack(spacing: 0) {
                HStack {
                    GlassIconButton(systemName: "xmark", label: "Cancel") { close() }
                    Spacer()
                    statsPill
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)

                Spacer(minLength: 16)
                VStack(spacing: 28) {
                    ProgressRing(fraction: model.loading.fraction, label: ringLabel, tint: model.isWaitingForPeers ? Self.amber : Theme.accent)
                    VStack(spacing: 6) {
                        Text(model.statusTitle)
                            .font(.system(size: 22, weight: .semibold))
                            .tracking(-0.3)
                            .foregroundStyle(.white)
                            .contentTransition(.opacity)
                            .animation(.easeInOut, value: model.statusTitle)
                        Text(model.statusDetail)
                            .font(.system(size: 15).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.62))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                    StepBar(progress: model.loading, waitingForPeers: model.isWaitingForPeers).frame(width: 280)
                }
                .frame(maxWidth: 340)
                .padding(.horizontal, 20)
                .padding(.bottom, 40)
                Spacer(minLength: 16)

                VStack(spacing: 12) {
                    fileCard
                    if !model.footnote.isEmpty {
                        Text(model.footnote)
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.58))
                            .multilineTextAlignment(.center)
                    }
                    if let diag = model.diagnostics {
                        Text(diag)
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(Self.amber.opacity(0.9))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: 440)
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }
        }
    }

    static let amber = Color(red: 0xF5 / 255, green: 0x9E / 255, blue: 0x0B / 255)

    private var ringLabel: String {
        switch model.loading.step {
        case .peers, .info, .buffer: return "starting"
        case .play: return "ready"
        }
    }

    private var statsPill: some View {
        let peers = model.stats.connectedPeers
        return HStack(spacing: 8) {
            Circle().fill(peers > 0 ? Color(red: 0x34 / 255, green: 0xD3 / 255, blue: 0x99 / 255) : Self.amber)
                .frame(width: 8, height: 8)
            Text("\(peers) peer\(peers == 1 ? "" : "s")")
            Text("·").foregroundStyle(.white.opacity(0.35))
            Text(model.stats.downloadRate > 0 ? ByteFormat.rate(model.stats.downloadRate) : "— MB/s")
        }
        .font(.system(size: 13, weight: .semibold).monospacedDigit())
        .foregroundStyle(.white)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(Color.white.opacity(0.06), in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    private var fileCard: some View {
        let many = (model.info?.playableFiles.count ?? 0) > 1
        return Button {
            if many { model.showFilePicker = true }
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LinearGradient(colors: [Color(red: 0x1F / 255, green: 0x2A / 255, blue: 0x44 / 255), Color(red: 0x0B / 255, green: 0x0F / 255, blue: 0x18 / 255)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    if let poster = model.posterURL, let u = URL(string: poster) {
                        AsyncImage(url: u) { phase in
                            if let image = phase.image { image.resizable().scaledToFill() }
                        }
                    }
                    Image(systemName: "play.fill").font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
                }
                .frame(width: 40, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
                VStack(alignment: .leading, spacing: 3) {
                    Text(ReleaseName.displayTitle(model.file?.name ?? model.title))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !model.fileDetail.isEmpty {
                        Text(model.fileDetail).font(.system(size: 13)).foregroundStyle(.white.opacity(0.58)).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 0)
                if many {
                    Text("Change").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
                }
            }
            .padding(12)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!many)
        .accessibilityHint(many ? "Choose another file" : "")
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .frame(width: 64, height: 64)
                .glassPanel(radius: 18)
            Text("Couldn't stream this").font(.lattoTitle).foregroundStyle(.white)
            Text(message).font(.lattoBody).foregroundStyle(Theme.textTertiary).multilineTextAlignment(.center).frame(maxWidth: 320)
            Spacer()
            Button("Close") { close() }.buttonStyle(PillButtonStyle())
                .padding(.horizontal, Theme.pagePadding)
                .padding(.bottom, 16)
                .frame(maxWidth: 520)
        }
    }
}

/// Big ring with the real start-up percentage.
struct ProgressRing: View {
    let fraction: Double
    let label: String
    var tint: Color = Theme.accent
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.08), lineWidth: 6)
            Circle()
                .trim(from: 0, to: max(0.005, fraction))
                .stroke(tint, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(.easeOut(duration: 0.4), value: fraction)
            VStack(spacing: 2) {
                Text("\(Int((fraction * 100).rounded(.down)))%")
                    .font(.system(size: 44, weight: .bold).monospacedDigit())
                    .tracking(-1.5)
                    .foregroundStyle(.white)
                    .contentTransition(.numericText())
                    .animation(.easeOut(duration: 0.3), value: Int(fraction * 100))
                Text(label.uppercased())
                    .font(.system(size: 12, weight: .semibold))
                    .tracking(2)
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
        .frame(width: 176, height: 176)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading, \(Int(fraction * 100)) percent")
    }
}

/// Peers · Info · Buffer · Play, each with its own little bar.
struct StepBar: View {
    let progress: LoadingProgress
    /// Paints the Peers step amber while nobody is connected.
    var waitingForPeers = false
    var body: some View {
        HStack(spacing: 6) {
            ForEach(LoadingProgress.Step.allCases, id: \.self) { step in
                let waiting = waitingForPeers && step == .peers
                let fill = waiting ? 1 : progress.fill(of: step)
                let past = step.rawValue < progress.step.rawValue
                VStack(spacing: 8) {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.10))
                            Capsule().fill(waiting ? StreamView.amber : past ? Color.white.opacity(0.85) : Theme.accent)
                                .frame(width: g.size.width * fill)
                                .animation(.easeOut(duration: 0.4), value: fill)
                        }
                    }
                    .frame(height: 4)
                    Text(step.label)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(waiting ? StreamView.amber : step == progress.step ? .white : past ? .white.opacity(0.72) : .white.opacity(0.55))
                }
                .frame(maxWidth: .infinity)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(progress.step.rawValue + 1) of 4, \(progress.step.label)\(waitingForPeers ? ", waiting for peers" : "")")
    }
}

/// Owns the player for one stream and saves the position when it goes away.
struct PlayerContainer: View {
    let urls: TorrentEngine.StreamURLs
    let kind: PlayerKind
    let resumeAt: Double?
    @ObservedObject var model: StreamModel
    let onClose: () -> Void

    var body: some View {
        switch kind {
        case .native:
            NativePlayerHost(urls: urls, resumeAt: resumeAt, model: model, onClose: onClose)
        case .vlc:
            #if canImport(VLCKitSPM)
            VLCPlayerHost(url: urls.local, resumeAt: resumeAt, model: model, onClose: onClose)
            #else
            NativePlayerHost(urls: urls, resumeAt: resumeAt, model: model, onClose: onClose)
            #endif
        }
    }
}

struct NativePlayerHost: View {
    @StateObject private var controller: NativePlayerController
    @ObservedObject private var model: StreamModel
    private let onClose: () -> Void

    init(urls: TorrentEngine.StreamURLs, resumeAt: Double?, model: StreamModel, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        _controller = StateObject(wrappedValue: NativePlayerController(urls: urls, resumeAt: resumeAt, onProgress: { [weak model] pos, dur in
            MainActor.assumeIsolated { model?.savePosition(pos, duration: dur) }
        }, onFailure: { [weak model] in
            MainActor.assumeIsolated { model?.fallbackToVLC() }
        }))
    }

    var body: some View {
        PlayerScreen(controller: controller, title: model.title, subtitle: model.file?.name ?? "",
                     canChooseFile: (model.info?.playableFiles.count ?? 0) > 1,
                     onChooseFile: { model.showFilePicker = true },
                     onClose: onClose) {
            ZStack {
                NativeVideoSurface(controller: controller)
                if controller.isExternal {
                    // The picture is on the TV; this screen becomes the remote.
                    Color.black.opacity(0.75)
                    VStack(spacing: 10) {
                        Image(systemName: "tv").font(.system(size: 40, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
                        Text("Playing on \(controller.externalName)").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                    }
                    .allowsHitTesting(false)
                }
            }
        } extraButtons: {
            HStack(spacing: 4) {
                if controller.isExternal {
                    Label("On \(controller.externalName)", systemImage: "tv")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.accent.opacity(0.15), in: Capsule())
                        .padding(.trailing, 4)
                }
                #if os(iOS)
                AirPlayButton(onWillOpen: { controller.prepareForAirPlay() })
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("AirPlay")
                if AVPictureInPictureController.isPictureInPictureSupported() {
                    PlayerBarIcon(systemName: "pip.enter", label: "Picture in Picture") { controller.pip?.startPictureInPicture() }
                }
                #else
                AirPlayButton(player: controller.player, onWillOpen: { controller.prepareForAirPlay() })
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("AirPlay")
                #endif
            }
        }
        .onDisappear { controller.teardown() }
    }
}

#if canImport(VLCKitSPM)
struct VLCPlayerHost: View {
    @StateObject private var controller: VLCController
    @ObservedObject private var model: StreamModel
    private let onClose: () -> Void

    init(url: URL, resumeAt: Double?, model: StreamModel, onClose: @escaping () -> Void) {
        self.model = model
        self.onClose = onClose
        _controller = StateObject(wrappedValue: VLCController(url: url, resumeAt: resumeAt) { [weak model] pos, dur in
            MainActor.assumeIsolated { model?.savePosition(pos, duration: dur) }
        })
    }

    @State private var showAirPlayHelp = false

    var body: some View {
        PlayerScreen(controller: controller, title: model.title, subtitle: model.file?.name ?? "",
                     canChooseFile: (model.info?.playableFiles.count ?? 0) > 1,
                     holdControls: showAirPlayHelp,
                     onChooseFile: { model.showFilePicker = true },
                     onClose: onClose) {
            VLCSurface(controller: controller)
        } extraButtons: {
            PlayerBarIcon(systemName: "airplayvideo", label: "AirPlay") { showAirPlayHelp = true }
                .popover(isPresented: $showAirPlayHelp, arrowEdge: .top) {
                    AirPlayHelp(reason: model.compatReason,
                                canSwitch: model.canSwitchToApplePlayer,
                                onSwitch: {
                                    showAirPlayHelp = false
                                    let at = controller.seconds
                                    controller.teardown()
                                    model.switchToApplePlayer(at: at)
                                })
                        .presentationCompactAdaptation(.popover)
                }
        }
        .onDisappear { controller.teardown() }
    }
}
#endif

/// Shown by the AirPlay button when the file plays in the compatibility player,
/// which can't hand video to an AirPlay receiver.
struct AirPlayHelp: View {
    let reason: String?
    var canSwitch = false
    var onSwitch: () -> Void = {}
    #if os(macOS)
    @State private var otherScreens: [NSScreen] = []
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("AirPlay isn't available for this file", systemImage: "airplayvideo")
                .font(.system(size: 15, weight: .semibold))
            Text("It plays in the compatibility player because \(reason ?? "Apple's player can't open this file"). That player can't send video to an AirPlay device.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if canSwitch {
                Button(action: onSwitch) {
                    Label("Use Apple's player for AirPlay", systemImage: "airplayvideo")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                Text("Turns off “Always use VLC player” and picks up where you are.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                #if os(iOS)
                Text("To watch on a TV, open Control Center and choose Screen Mirroring.")
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                #else
                Text("To watch on a TV, choose Screen Mirroring in Control Center in the menu bar, then pick your TV and “Use As Separate Display”.")
                    .font(.system(size: 13, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(otherScreens, id: \.self) { screen in
                    Button {
                        PlayerWindowMover.move(to: screen)
                    } label: {
                        Label("Play full screen on \(screen.localizedName)", systemImage: "tv")
                            .font(.system(size: 14, weight: .semibold))
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                }
                #endif
            }
        }
        .padding(16)
        .frame(width: 320)
        #if os(macOS)
        .onAppear { otherScreens = PlayerWindowMover.otherScreens() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            otherScreens = PlayerWindowMover.otherScreens()
        }
        #endif
    }
}

#if os(macOS)
/// Puts the player window on another display (an AirPlay TV used as a separate
/// display shows up as one) and makes it full screen there.
enum PlayerWindowMover {
    static func playerWindow() -> NSWindow? {
        PlayerFullScreen.window
            ?? NSApp.windows.first { $0.identifier?.rawValue.contains("player") == true && $0.isVisible }
            ?? NSApp.mainWindow
    }

    static func otherScreens() -> [NSScreen] {
        let current = playerWindow()?.screen ?? NSScreen.main
        return NSScreen.screens.filter { $0 != current }
    }

    static func move(to screen: NSScreen) {
        guard let window = playerWindow() else { return }
        let wasFull = window.styleMask.contains(.fullScreen)
        func place() {
            window.setFrame(screen.visibleFrame, display: true, animate: false)
            window.toggleFullScreen(nil)
        }
        if wasFull {
            window.toggleFullScreen(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { place() }
        } else {
            place()
        }
    }
}
#endif

struct FilePickerSheet: View {
    let info: TorrentInfo
    let selected: Int?
    let onPick: (TorrentFile) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var showAll = false

    private var files: [TorrentFile] {
        showAll ? info.files.filter { !$0.isPadding } : info.playableFiles.sorted { $0.fullPath.localizedStandardCompare($1.fullPath) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Capsule().fill(Color.white.opacity(0.15)).frame(width: 40, height: 4).frame(maxWidth: .infinity).padding(.top, 10)
            VStack(alignment: .leading, spacing: 6) {
                Text("Choose what to play").font(.lattoTitle).foregroundStyle(.white)
                Text("\(info.name) · \(info.files.count) files · \(ByteFormat.string(info.totalLength))")
                    .font(.lattoCaption).foregroundStyle(Theme.textTertiary).lineLimit(2)
            }
            .padding(.horizontal, Theme.pagePadding)
            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(files) { f in
                        Button {
                            onPick(f)
                            dismiss()
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: f.kind == .audio ? "music.note" : f.kind == .video ? "film" : "doc")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 40, height: 40)
                                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(f.name).font(.system(size: 15, weight: .medium)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                                    Text(ByteFormat.string(f.length)).font(.lattoCaption).foregroundStyle(Theme.textTertiary)
                                }
                                Spacer(minLength: 0)
                                if f.index == selected {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent).font(.system(size: 20))
                                }
                            }
                            .padding(12)
                            .frame(minHeight: 64)
                            .glassPanel(radius: 18)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PressableStyle(radius: 18))
                        .disabled(!f.kind.isPlayable)
                        .opacity(f.kind.isPlayable ? 1 : 0.45)
                    }
                }
                .padding(.horizontal, Theme.pagePadding)
            }
            Toggle("Show all files", isOn: $showAll)
                .tint(Theme.accent)
                .foregroundStyle(.white)
                .frame(minHeight: 44)
                .padding(.horizontal, Theme.pagePadding)
                .padding(.bottom, 12)
        }
        .background(Color(white: 0.04).ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .presentationCornerRadius(Theme.sheetRadius)
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 520)
        #endif
    }
}
