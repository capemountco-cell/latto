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
    @Published var elapsed: TimeInterval = 0

    private var session: TorrentSession?
    private weak var library: LibraryStore?
    private var startedAt = Date()
    private var clock: Timer?
    private var preparing = false

    init(request: StreamRequest) {
        self.request = request
        stats.name = request.title
    }

    var title: String { info?.name ?? request.title }

    func start(library: LibraryStore) {
        guard session == nil else { return }
        self.library = library
        library.recordPlay(magnet: request.magnet, title: request.title, posterURL: request.posterURL, sizeBytes: request.sizeBytes)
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
        clock?.invalidate()
        clock = nil
        session?.onStats = nil
        session?.onInfo = nil
        if let s = session { TorrentEngine.shared.release(s) }
        session = nil
    }

    private func receive(_ info: TorrentInfo) {
        guard self.info == nil else { return }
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
        showFilePicker = false
        guard f.index != file?.index else { return }
        file = f
        urls = nil
        preparing = false
        playerKind = Self.kind(for: f)
        session?.selectFile(f.index)
        prepareIfReady()
    }

    static func kind(for f: TorrentFile) -> PlayerKind {
        if UserDefaults.standard.bool(forKey: "preferVLC") && VLCAvailability.isAvailable { return .vlc }
        if MediaKind.isNativelyPlayable(fileName: f.name) { return .native }
        // MKV is repackaged for the system player (AirPlay, PiP); VLC is the fallback.
        if HLSRemuxer.isCandidate(fileName: f.name) { return .native }
        return VLCAvailability.isAvailable ? .vlc : .native
    }

    private func receive(_ s: TorrentStats) {
        stats = s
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
                        // Codecs the system player can't take (DTS, VP9, …): hand the file to VLC.
                        result = try await TorrentEngine.shared.streamURLs(session: session, file: file)
                        if self.file?.index == file.index { self.playerKind = VLCAvailability.isAvailable ? .vlc : .native }
                    }
                } else {
                    result = try await TorrentEngine.shared.streamURLs(session: session, file: file)
                }
                if self.file?.index == file.index { self.urls = result }
            } catch {
                self.errorMessage = "Couldn't start the local stream: \(error.localizedDescription)"
            }
            self.preparing = false
        }
    }

    /// The system player refused the stream before it started: try VLC with the raw file.
    func fallbackToVLC() {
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
        library?.updatePlayback(request.magnet.infoHashHex, fileIndex: file.index, fileName: file.name, position: seconds, duration: duration)
    }

    var resumePosition: Double? {
        guard let r = request.resumePosition, request.resumeFile == nil || request.resumeFile == file?.index else { return nil }
        return r
    }

    var statusTitle: String {
        switch stats.phase {
        case .connecting: return elapsed > 20 ? "Still looking for peers" : "Finding peers…"
        case .fetchingMetadata: return "Reading torrent info…"
        case .buffering: return "Buffering the start…"
        case .streaming, .complete: return "Starting playback…"
        case .failed: return "Something went wrong"
        }
    }

    var statusSubtitle: String {
        switch stats.phase {
        case .connecting:
            return elapsed > 20 ? "This torrent may have few seeders. Hang tight, or try another result." : "Asking trackers who has this torrent."
        case .fetchingMetadata:
            return "Connected to \(stats.connectedPeers) peer\(stats.connectedPeers == 1 ? "" : "s"). Getting the file list."
        case .buffering:
            return "Downloading the first pieces of \(file?.name ?? "the video")."
        case .streaming, .complete:
            return "Ready."
        case .failed(let m):
            return m
        }
    }

    var progress: Double {
        switch stats.phase {
        case .connecting: return min(0.15, elapsed / 120)
        case .fetchingMetadata: return 0.15 + 0.25 * stats.metadataProgress
        case .buffering: return 0.45
        case .streaming, .complete: return 1
        case .failed: return 0
        }
    }
}

enum VLCAvailability {
    #if canImport(VLCKitSPM)
    static let isAvailable = true
    #else
    static let isAvailable = false
    #endif
}
