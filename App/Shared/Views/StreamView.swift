import SwiftUI
import AVKit
import LattoCore

struct StreamView: View {
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: StreamModel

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
        .onAppear { model.start(library: library) }
        .onDisappear { model.stop() }
        .sheet(isPresented: $model.showFilePicker) {
            if let info = model.info {
                FilePickerSheet(info: info, selected: model.file?.index) { model.choose($0) }
            }
        }
    }

    private func close() {
        model.stop()
        dismiss()
    }

    // MARK: Loading

    private var loadingState: some View {
        ZStack {
            if let poster = model.request.posterURL, let u = URL(string: poster) {
                AsyncImage(url: u) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill().blur(radius: 40).opacity(0.35).scaleEffect(1.2)
                    }
                }
                .ignoresSafeArea()
            }
            AuroraBackdrop(intensity: 0.8)
            VStack(spacing: 0) {
                HStack {
                    GlassIconButton(systemName: "xmark", label: "Cancel") { close() }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                Spacer()
                VStack(spacing: 28) {
                    OrbitLoader(progress: model.progress)
                    VStack(spacing: 10) {
                        Text(model.statusTitle)
                            .font(.lattoTitle)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .contentTransition(.opacity)
                            .animation(.easeInOut, value: model.statusTitle)
                        Text(model.statusSubtitle)
                            .font(.lattoBody)
                            .foregroundStyle(Theme.textTertiary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 320)
                    }
                    VStack(spacing: 10) {
                        Text(model.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(0.05), in: Capsule())
                            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
                        Text("\(Int(model.elapsed))s · \(model.request.magnet.infoHashHex.prefix(12))…")
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .tracking(1.5)
                            .foregroundStyle(.white.opacity(0.3))
                    }
                }
                .padding(.horizontal, 24)
                Spacer()
                VStack(spacing: 12) {
                    StatusHUD(items: hudItems(compact: false), live: model.stats.connectedPeers > 0)
                    if let info = model.info, info.playableFiles.count > 1 {
                        Button { model.showFilePicker = true } label: { Label("Choose file", systemImage: "list.bullet") }
                            .buttonStyle(PillButtonStyle(variant: .secondary))
                    }
                    Button { close() } label: { Label("Cancel", systemImage: "xmark") }
                        .buttonStyle(PillButtonStyle(variant: .secondary))
                }
                .padding(.horizontal, Theme.pagePadding)
                .padding(.bottom, 16)
                .frame(maxWidth: 520)
            }
        }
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

    private func hudItems(compact: Bool) -> [(String, String)] {
        let s = model.stats
        var items: [(String, String)] = [("person.2.fill", "\(s.connectedPeers)")]
        items.append(("arrow.down", ByteFormat.rate(s.downloadRate)))
        if s.activeWebSeeds > 0 && !compact { items.append(("globe", "web seed")) }
        if model.file != nil { items.append(("chart.bar.fill", "\(Int(s.fileProgress * 100))%")) }
        return items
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
            NativeVideoSurface(controller: controller)
        } extraButtons: {
            HStack(spacing: 12) {
                if controller.isExternal {
                    Label("On TV", systemImage: "tv").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
                }
                #if os(iOS)
                if AVPictureInPictureController.isPictureInPictureSupported() {
                    GlassIconButton(systemName: "pip.enter", label: "Picture in Picture") { controller.pip?.startPictureInPicture() }
                }
                AirPlayButton()
                    .frame(width: 44, height: 44)
                    .background(Material.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 1))
                    .accessibilityLabel("AirPlay")
                #else
                AirPlayButton(player: controller.player)
                    .frame(width: 44, height: 44)
                    .background(Material.ultraThinMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 1))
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

    var body: some View {
        PlayerScreen(controller: controller, title: model.title, subtitle: model.file?.name ?? "",
                     canChooseFile: (model.info?.playableFiles.count ?? 0) > 1,
                     onChooseFile: { model.showFilePicker = true },
                     onClose: onClose) {
            VLCSurface(controller: controller)
        } extraButtons: {
            EmptyView()
        }
        .onDisappear { controller.teardown() }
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
                        .buttonStyle(PressableStyle())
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
