#if canImport(Network)
import XCTest
@testable import LattoCore

/// End-to-end checks against the public Sintel torrent (Blender Foundation, CC-BY).
/// Run only when LATTO_NETWORK_TESTS=1 (CI sets it).
final class StreamingIntegrationTests: XCTestCase {
    let sintelHash = "08ada5a7a6183aae1e09d831df6748d566095a10"

    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["LATTO_NETWORK_TESTS"] == "1", "network tests disabled")
    }

    private func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("latto-it-\(UUID().uuidString)")
    }

    private func waitForInfo(_ session: TorrentSession, seconds: Int) async throws -> TorrentInfo? {
        for _ in 0..<(seconds * 2) {
            if let info = session.currentInfo { return info }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        return nil
    }

    /// Web seed + .torrent URL: metadata, piece download, SHA-1 checks and HTTP range serving.
    func testStreamsSintelOverLocalHTTP() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = TorrentEngine(cacheRoot: root)
        defer { engine.stopAll() }
        let magnet = try MagnetLink(string: "magnet:?xt=urn:btih:\(sintelHash)&dn=Sintel&tr=udp%3A%2F%2Ftracker.opentrackr.org%3A1337&ws=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2F&xs=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2Fsintel.torrent")
        let session = engine.session(for: magnet)
        let maybeInfo = try await waitForInfo(session, seconds: 60)
        let info = try XCTUnwrap(maybeInfo, "metadata never arrived")
        let movie = try XCTUnwrap(info.defaultStreamFile)
        XCTAssertEqual(movie.name, "Sintel.mp4")
        let url = try await engine.streamURL(session: session, file: movie)

        var head = URLRequest(url: url, timeoutInterval: 120)
        head.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        let (data, response) = try await URLSession.shared.data(for: head)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 206)
        XCTAssertEqual(http.value(forHTTPHeaderField: "Content-Range"), "bytes 0-1023/\(movie.length)")
        XCTAssertEqual(data.count, 1024)
        XCTAssertEqual(String(data: data.subdata(in: 4..<8), encoding: .ascii), "ftyp")

        // A suffix range, the way players look for an index at the end of the file.
        var tail = URLRequest(url: url, timeoutInterval: 120)
        tail.setValue("bytes=-4096", forHTTPHeaderField: "Range")
        let (tailData, tailResponse) = try await URLSession.shared.data(for: tail)
        XCTAssertEqual((tailResponse as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(tailData.count, 4096)

        // A range in the middle, crossing a piece boundary.
        let mid = Int64(info.pieceLength) * 300 - 100
        var middle = URLRequest(url: url, timeoutInterval: 120)
        middle.setValue("bytes=\(mid)-\(mid + 299)", forHTTPHeaderField: "Range")
        let (midData, _) = try await URLSession.shared.data(for: middle)
        XCTAssertEqual(midData.count, 300)

        // Out of range → 416.
        var bad = URLRequest(url: url, timeoutInterval: 30)
        bad.setValue("bytes=\(movie.length + 10)-", forHTTPHeaderField: "Range")
        let (_, badResponse) = try await URLSession.shared.data(for: bad)
        XCTAssertEqual((badResponse as? HTTPURLResponse)?.statusCode, 416)
    }

    /// Peers only (no web seed, no .torrent URL): trackers, peer wire and ut_metadata.
    /// Skips rather than fails when no peer answers, because swarm health is outside our control.
    func testFetchesMetadataFromPeers() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = TorrentEngine(cacheRoot: root)
        defer { engine.stopAll() }
        let magnet = try MagnetLink(string: "magnet:?xt=urn:btih:\(sintelHash)&dn=Sintel")
        let session = engine.session(for: magnet)
        var lastStats = TorrentStats()
        session.onStats = { lastStats = $0 }
        guard let info = try await waitForInfo(session, seconds: 90) else {
            throw XCTSkip("No peer delivered metadata within 90 s (connected peers: \(lastStats.connectedPeers), known: \(lastStats.knownPeers))")
        }
        XCTAssertEqual(info.infoHashHex, sintelHash)
        print("Peer metadata OK – connected peers: \(lastStats.connectedPeers), known: \(lastStats.knownPeers)")
    }
}
#endif
