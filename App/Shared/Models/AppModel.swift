import Foundation
import SwiftUI
import LattoCore

/// What to open in the stream screen.
struct StreamRequest: Identifiable, Equatable {
    let id = UUID()
    var magnet: MagnetLink
    var title: String
    var posterURL: String?
    var sizeBytes: Int64?
    var resumeFile: Int?
    var resumePosition: Double?
}

enum AppTab: Hashable { case home, browse, library, settings }

@MainActor
final class AppModel: ObservableObject {
    @Published var tab: AppTab = .home
    @Published var activeStream: StreamRequest?
    #if os(macOS)
    /// What the separate player window shows.
    @Published var playerRequest: StreamRequest?
    #endif
    @Published var featured: [FeaturedItem] = []
    @Published var toast: String?
    @Published var resolving = false

    let library = LibraryStore()
    let search = SearchService()

    init() {
        TorrentEngine.shared.cacheLimit = Int64(UserDefaults.standard.object(forKey: "cacheLimitGB") as? Int ?? 8) * 1_073_741_824
        featured = FeaturedService.cached()
    }

    func loadFeatured() async {
        if let items = try? await FeaturedService.fetch(), !items.isEmpty { featured = items }
    }

    func play(magnet: MagnetLink, title: String? = nil, posterURL: String? = nil, sizeBytes: Int64? = nil) {
        DebugLog.log("play \(magnet.infoHashHex.prefix(8)) \(title ?? magnet.displayName ?? "")")
        let saved = library.item(magnet.infoHashHex)
        let name = title ?? saved?.title ?? magnet.displayName ?? "Torrent \(magnet.infoHashHex.prefix(8))"
        activeStream = StreamRequest(magnet: magnet, title: name, posterURL: posterURL ?? saved?.posterURL, sizeBytes: sizeBytes ?? saved?.sizeBytes,
                                     resumeFile: saved?.fileIndex, resumePosition: saved?.isInProgress == true ? saved?.position : nil)
    }

    func play(item: LibraryItem) {
        guard let m = try? MagnetLink(string: item.magnet) else { return }
        play(magnet: m, title: item.title, posterURL: item.posterURL, sizeBytes: item.sizeBytes)
    }

    func play(result: SearchResult) async {
        if let s = result.magnet, let m = try? MagnetLink(string: s) {
            play(magnet: m, title: result.name, sizeBytes: result.sizeBytes)
            return
        }
        guard let detail = result.detailURL, let url = URL(string: detail) else { return }
        resolving = true
        defer { resolving = false }
        do {
            let magnet = try await ExtToScraper.shared.resolveMagnet(detailPage: url)
            play(magnet: magnet, title: result.name, sizeBytes: result.sizeBytes)
        } catch {
            show("Couldn't get the magnet link from ext.to. Open it in the Browse tab instead.")
        }
    }

    /// Handles magnet: links, info-hashes and .torrent files opened from other apps.
    func open(url: URL) {
        if url.scheme?.lowercased() == "magnet" {
            if let m = try? MagnetLink(string: url.absoluteString) { play(magnet: m) } else { show("That magnet link isn't valid.") }
            return
        }
        if url.isFileURL {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url), let parsed = try? TorrentInfo.parseTorrentFile(data) else {
                show("That file isn't a valid .torrent.")
                return
            }
            PieceStore.saveInfo(parsed.info.rawInfo, directory: TorrentEngine.shared.cacheRoot.appendingPathComponent(parsed.info.infoHashHex, isDirectory: true))
            let magnet = MagnetLink(infoHash: parsed.info.infoHash, displayName: parsed.info.name, trackers: parsed.trackers, webSeeds: parsed.webSeeds)
            play(magnet: magnet, title: parsed.info.name, sizeBytes: parsed.info.totalLength)
        }
    }

    /// Accepts pasted text: a magnet URI or a bare info-hash.
    @discardableResult
    func openPasted(_ text: String?) -> Bool {
        guard let text, let m = MagnetLink.parse(userInput: text) else { return false }
        play(magnet: m)
        return true
    }

    func show(_ message: String) {
        toast = message
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            if self?.toast == message { self?.toast = nil }
        }
    }
}
