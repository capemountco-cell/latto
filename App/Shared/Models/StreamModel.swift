import Foundation
import SwiftUI
import LattoCore

enum PlayerKind: Equatable { case native, vlc }

@MainActor
final class StreamModel: ObservableObject {
    let request: StreamRequest
    @Published var stats = TorrentStats()
    @Published var info: TorrentInfo?
    @Published var file: TorrentFile?
    @Published var urls: TorrentEngine.StreamURLs?
    @Published var playerKind: PlayerKind = .native
    @Published var showFilePicker = false
    @Published var errorMessage: String?
    /// Why this file went to the compatibility player instead of Apple's (shown by its AirPlay button).
    @Published var compatReason: String?
    @Published var elapsed: TimeInterval = 0
    /// The ring and four-step bar on the loading screen.
    @Published var loading = LoadingProgress(stats: TorrentStats(), fileChosen: false)

    private var session: TorrentSession?
    private weak var library: LibraryStore?
    private var startedAt = Date()
    private var hasPlayed = false
    private var clock: Timer?
    private var preparing = false

    /// The cover: the one we were given, or one looked up from the title.
    @Published private(set) var posterURL: String?

    init(request: StreamRequest) {
        self.request = request
        posterURL = request.posterURL
        stats.name = request.title
    }

    var title: String { info?.name ?? request.title }

    func start(library: LibraryStore) {
        guard session == nil else { return }
        self.library = library
        library.recordPlay(magnet: request.magnet, title: request.title, posterURL: request.posterURL, sizeBytes: request.sizeBytes)
        if posterURL == nil {
            let id = request.magnet.infoHashHex, name = request.title
            Task { [weak self] in
                guard let url = await PosterService.cover(forRelease: name) else { return }
                self?.posterURL = url
                library.setPoster(id, url: url)
            }
        }
        let s = TorrentEngine.shared.session(for: request.magnet, preferredFile: request.resumeFile)
        session = s
        TorrentEngine.shared.hold(s)
        // The engine calls these on the main queue.
        s.onStats = { [weak self] st in MainActor.assumeIsolated { self?.receive(st) } }
        s.onInfo = { [weak self] info in MainActor.assumeIsolated { self?.receive(info) } }
        if let known = s.currentInfo { receive(known) }
        startedAt = Date()
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.elapsed = Date().timeIntervalSince(self.startedAt)
            }
        }
    }

    func stop() {
        DebugLog.log("StreamModel stop")
        if session != nil && !hasPlayed {
            // Closed without a frame playing: an error, or gave up waiting.
            if errorMessage != nil {
                PlayOutcomes.record(request.magnet.infoHashHex, .failed)
            } else if Date().timeIntervalSince(startedAt) > 20 {
                PlayOutcomes.record(request.magnet.infoHashHex, .stalled)
            }
        }
        clock?.invalidate()
        clock = nil
        session?.onStats = nil
        session?.onInfo = nil
        if let s = session { TorrentEngine.shared.release(s) }
        session = nil
    }

    private func receive(_ info: TorrentInfo) {
        guard self.info == nil else { return }
        DebugLog.log("info \(info.name) files=\(info.files.count)")
        self.info = info
        library?.updateTitle(request.magnet.infoHashHex, title: info.name)
        let playable = info.playableFiles
        if let resume = request.resumeFile, resume < info.files.count {
            choose(info.files[resume])
        } else if playable.count > 1, (playable[1].length * 3) > playable[0].length {
            // Several similar-sized videos (a season, an album): let the person pick.
            showFilePicker = true
        } else if let def = info.defaultStreamFile {
            choose(def)
        }
    }

    func choose(_ f: TorrentFile) {
        DebugLog.log("choose \(f.name)")
        showFilePicker = false
        guard f.index != file?.index else { return }
        file = f
        urls = nil
        preparing = false
        playerKind = Self.kind(for: f)
        compatReason = playerKind == .vlc ? Self.vlcReason(for: f) : nil
        session?.selectFile(f.index)
        prepareIfReady()
    }

    /// Why a file goes to the compatibility player before Apple's player is even tried.
    static func vlcReason(for f: TorrentFile) -> String {
        if UserDefaults.standard.bool(forKey: "preferVLC") { return "“Always use VLC player” is on in Settings" }
        let ext = (f.name as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "Apple's player can't open this kind of file" : "it's an \(ext) file, which Apple's player can't open"
    }

    /// True when the only thing keeping this file off Apple's player is the Settings switch.
    var canSwitchToApplePlayer: Bool {
        guard let file, playerKind == .vlc, UserDefaults.standard.bool(forKey: "preferVLC") else { return false }
        return MediaKind.isNativelyPlayable(fileName: file.name) || HLSRemuxer.isCandidate(fileName: file.name)
    }

    /// Turns "Always use VLC player" off and reopens this file in Apple's player
    /// (AirPlay, Picture in Picture) at the same spot.
    func switchToApplePlayer(at seconds: Double) {
        UserDefaults.standard.set(false, forKey: "preferVLC")
        guard let file else { return }
        handoffPosition = seconds > 5 ? seconds : nil
        compatReason = nil
        urls = nil
        preparing = false
        playerKind = Self.kind(for: file)
        prepareIfReady()
    }

    /// Where to pick up after switching players mid-file.
    private var handoffPosition: Double?

    static func kind(for f: TorrentFile) -> PlayerKind {
        if UserDefaults.standard.bool(forKey: "preferVLC") && VLCAvailability.isAvailable { return .vlc }
        if MediaKind.isNativelyPlayable(fileName: f.name) { return .native }
        // MKV is repackaged for the system player (AirPlay, PiP); VLC is the fallback.
        if HLSRemuxer.isCandidate(fileName: f.name) { return .native }
        return VLCAvailability.isAvailable ? .vlc : .native
    }

    private func receive(_ s: TorrentStats) {
        if DebugLog.enabled, s.phase != stats.phase || s.connectedPeers != stats.connectedPeers || s.headReady != stats.headReady {
            DebugLog.log("stats phase=\(s.phase) peers=\(s.connectedPeers)/\(s.knownPeers) head=\(s.headReady) rate=\(Int(s.downloadRate))")
        }
        stats = s
        let fresh = LoadingProgress(stats: s, fileChosen: file != nil && s.selectedFile == file?.index)
        loading = fresh.atLeast(loading)
        if case .failed(let message) = s.phase { errorMessage = message }
        prepareIfReady()
    }

    private func prepareIfReady() {
        guard urls == nil, !preparing, let session, let file, stats.headReady, stats.selectedFile == file.index else { return }
        preparing = true
        let kind = playerKind
        Task {
            do {
                var result: TorrentEngine.StreamURLs
                if kind == .native && HLSRemuxer.isCandidate(fileName: file.name) {
                    do {
                        result = try await TorrentEngine.shared.hlsURLs(session: session, file: file)
                    } catch {
                        DebugLog.log("hls failed \(error)")
                        self.compatReason = Self.describe(error)
                        // Codecs the system player can't take (DTS, VP9, …): hand the file to VLC.
                        result = try await TorrentEngine.shared.streamURLs(session: session, file: file)
                        if self.file?.index == file.index { self.playerKind = VLCAvailability.isAvailable ? .vlc : .native }
                    }
                } else {
                    result = try await TorrentEngine.shared.streamURLs(session: session, file: file)
                }
                DebugLog.log("urls ready kind=\(self.playerKind) local=\(result.local)")
                if self.file?.index == file.index { self.urls = result }
            } catch {
                DebugLog.log("stream start error \(error)")
                self.errorMessage = "Couldn't start the local stream: \(error.localizedDescription)"
            }
            self.preparing = false
        }
    }

    static func describe(_ error: Error) -> String {
        if let m = error as? MatroskaError {
            switch m {
            case .unsupported(let what): return "it uses \(what), which Apple's player can't take"
            case .notMatroska: return "the file isn't a standard MKV"
            case .truncated, .needMore: return "the file's index couldn't be read"
            }
        }
        return error.localizedDescription
    }

    /// The system player refused the stream before it started: try VLC with the raw file.
    func fallbackToVLC() {
        DebugLog.log("fallbackToVLC")
        if compatReason == nil { compatReason = "Apple's player couldn't open this file" }
        guard playerKind == .native, VLCAvailability.isAvailable, let session, let file else {
            if playerKind == .native { errorMessage = "This file's format can't be played." }
            return
        }
        Task {
            if let direct = try? await TorrentEngine.shared.streamURLs(session: session, file: file), self.file?.index == file.index {
                self.playerKind = .vlc
                self.urls = direct
            }
        }
    }

    /// Saved by the players every few seconds and when the screen closes.
    func savePosition(_ seconds: Double, duration: Double) {
        guard let file else { return }
        if seconds > 1 && !hasPlayed {
            hasPlayed = true
            PlayOutcomes.record(request.magnet.infoHashHex, .played)
        }
        library?.updatePlayback(request.magnet.infoHashHex, fileIndex: file.index, fileName: file.name, position: seconds, duration: duration)
    }

    var resumePosition: Double? {
        if let h = handoffPosition { return h }
        guard let r = request.resumePosition, request.resumeFile == nil || request.resumeFile == file?.index else { return nil }
        return r
    }

    var statusTitle: String {
        if case .failed = stats.phase { return "Something went wrong" }
        switch loading.step {
        case .peers: return elapsed > 20 ? "Still looking for peers" : "Finding peers"
        case .info: return file == nil && info != nil ? "Choose a file" : "Reading torrent info"
        case .buffer: return isWaitingForPeers ? "Waiting for peers" : "Buffering"
        case .play: return "Starting playback"
        }
    }

    /// The torrent info is in but nobody is sending data yet.
    var isWaitingForPeers: Bool {
        loading.step == .buffer && stats.connectedPeers == 0 && stats.downloadRate < 1024 && stats.headProgress < 1
    }

    /// One line of live numbers under the title.
    var statusDetail: String {
        if case .failed(let m) = stats.phase { return m }
        let peers = "\(stats.connectedPeers) peer\(stats.connectedPeers == 1 ? "" : "s")"
        switch loading.step {
        case .peers:
            return stats.knownPeers > 0 ? "Found \(stats.knownPeers) peers · connecting" : "Asking trackers who has this torrent"
        case .info:
            if file == nil && info != nil { return "This torrent has several videos" }
            return "Connected to \(peers) · file list \(Int(stats.metadataProgress * 100))%"
        case .buffer:
            if isWaitingForPeers && stats.headProgress == 0 {
                return "Torrent info is ready. Looking for someone to download from."
            }
            let total = Double(stats.headBytes)
            let have = total * stats.headProgress
            var text = "\(Self.mb(have)) of \(Self.mb(total))"
            if stats.downloadRate > 1024, total > have {
                text += " · about \(max(1, Int(((total - have) / stats.downloadRate).rounded(.up)))) s left"
            } else if stats.connectedPeers == 0 {
                text += " · waiting for peers"
            }
            return text
        case .play:
            return HLSRemuxer.isCandidate(fileName: file?.name ?? "") && playerKind == .native ? "Reading the video index" : "Opening the player"
        }
    }

    /// Shown under the file card once a start has taken more than 15 s, so a stuck
    /// stream says where it is stuck: trackers, finding peers, or peers not answering.
    var diagnostics: String? {
        guard elapsed > 15, loading.step != .play, stats.connectedPeers == 0, stats.downloadRate < 1024 else { return nil }
        let s = stats
        var parts = ["Trackers \(s.trackersAnswered) of \(s.trackersTotal) answered", "\(s.knownPeers) peers found"]
        if s.peersTried > 0 { parts.append("\(s.peersTried) tried, \(s.peersAnswered) answered") }
        var line = parts.joined(separator: " · ")
        if s.knownPeers > 20 && s.peersTried > 20 && s.peersAnswered == 0 {
            line += "\nPeers aren't answering. A VPN, firewall or network that blocks BitTorrent can cause this."
        } else if s.trackersTotal > 0 && s.trackersAnswered == 0 {
            line += "\nNo tracker answered. Check the internet connection."
        } else if s.knownPeers == 0 && s.trackersAnswered > 0 {
            line += "\nNobody is sharing this torrent right now. Try another result."
        }
        return line
    }

    var footnote: String {
        switch loading.step {
        case .peers: return elapsed > 20 ? "Few seeders? This can take up to a minute." : "Most torrents connect in a few seconds."
        case .info: return "The file list comes from the peers themselves."
        case .buffer: return isWaitingForPeers ? "Few seeders? This can take up to a minute." : ""
        case .play: return ""
        }
    }

    static func mb(_ bytes: Double) -> String {
        let m = bytes / 1_048_576
        return m >= 10 ? "\(Int(m.rounded())) MB" : String(format: "%.1f MB", m)
    }

    /// "MKV · 2.4 GB · plays with AirPlay"
    var fileDetail: String {
        var parts: [String] = []
        if let f = file {
            let ext = (f.name as NSString).pathExtension.uppercased()
            if !ext.isEmpty { parts.append(ext) }
            parts.append(ByteFormat.string(f.length))
            parts.append(playerKind == .native ? "plays with AirPlay" : "compatibility player")
        } else if let size = request.sizeBytes, size > 0 {
            parts.append(ByteFormat.string(size))
        }
        return parts.joined(separator: " · ")
    }
}

enum VLCAvailability {
    #if canImport(VLCKitSPM)
    static let isAvailable = true
    #else
    static let isAvailable = false
    #endif
}
