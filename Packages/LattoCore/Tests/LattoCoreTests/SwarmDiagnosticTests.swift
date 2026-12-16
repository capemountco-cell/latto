#if canImport(Network)
import XCTest
@testable import LattoCore

/// Downloads real data from peers only (no web seeds), the way a TV-show or film
/// torrent streams in the app. Uses Debian's current netinst image: a big, legal,
/// TCP-heavy swarm. Run only when LATTO_SWARM_TEST=1; prints peer and speed
/// numbers every 5 seconds so a failure says where it stalls.
final class SwarmDiagnosticTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LATTO_SWARM_TEST"] == "1", "swarm test disabled")
    }

    /// Live tracker scrape of two well-known torrents: Sintel and Big Buck Bunny.
    func testScrapeAnswers() async throws {
        let hashes = ["08ada5a7a6183aae1e09d831df6748d566095a10", "dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c"]
        let start = Date()
        let counts = await SwarmProbe.check(hashes)
        for h in hashes {
            let c = counts[h]
            print("[swarm] scrape \(h.prefix(8)): seeders=\(c?.seeders ?? -1) leechers=\(c?.leechers ?? -1) completed=\(c?.completed ?? -1)")
        }
        print("[swarm] scrape took \(String(format: "%.1f", Date().timeIntervalSince(start))) s")
        XCTAssertFalse(counts.isEmpty, "no tracker answered the scrape")
    }

    func testDownloadsFromPeersOnly() async throws {
        let listing = URL(string: "https://cdimage.debian.org/debian-cd/current/amd64/bt-cd/")!
        let (html, _) = try await URLSession.shared.data(from: listing)
        let page = String(decoding: html, as: UTF8.self)
        guard let r = page.range(of: #"debian-[0-9.]+-amd64-netinst\.iso\.torrent"#, options: .regularExpression) else {
            throw XCTSkip("Debian listing has no netinst torrent")
        }
        let (torrent, _) = try await URLSession.shared.data(from: listing.appendingPathComponent(String(page[r])))
        let parsed = try TorrentInfo.parseTorrentFile(torrent)
        print("[swarm] \(parsed.info.name) · \(parsed.info.pieceCount) pieces of \(parsed.info.pieceLength) · trackers: \(parsed.trackers)")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("latto-swarm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = TorrentEngine(cacheRoot: root)
        defer { engine.stopAll() }
        // Peers only: metadata from the saved info, data from the swarm, no web seeds.
        PieceStore.saveInfo(parsed.info.rawInfo, directory: root.appendingPathComponent(parsed.info.infoHashHex, isDirectory: true))
        let magnet = MagnetLink(infoHash: parsed.info.infoHash, displayName: parsed.info.name, trackers: parsed.trackers, webSeeds: [])
        let session = engine.session(for: magnet)
        var last = TorrentStats()
        session.onStats = { last = $0 }

        let want = 4 * 1024 * 1024
        let start = Date()
        let reader = Task { () -> Int in
            var got = 0
            while got < want {
                let d = try await session.read(file: 0, offset: Int64(got), maxLength: want - got)
                if d.isEmpty { break }
                got += d.count
            }
            return got
        }
        var finished = false
        for tick in 1...24 {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            print("[swarm] \(tick * 5)s · connected \(last.connectedPeers) · known \(last.knownPeers) · \(Int(last.downloadRate / 1024)) KB/s · downloaded \(last.downloadedBytes / 1024) KB · head \(Int(last.headProgress * 100))% · phase \(last.phase)")
            if last.downloadedBytes >= Int64(want) { finished = true; break }
        }
        reader.cancel()
        let secs = Date().timeIntervalSince(start)
        print("[swarm] result: \(last.downloadedBytes / 1024) KB in \(Int(secs)) s from \(last.connectedPeers) peers (known \(last.knownPeers))")
        XCTAssertGreaterThan(last.knownPeers, 0, "trackers returned no peers")
        XCTAssertGreaterThan(last.connectedPeers, 0, "no peer completed a handshake")
        XCTAssertTrue(finished || last.downloadedBytes > 0, "peers connected but no data arrived")
    }
}
#endif
