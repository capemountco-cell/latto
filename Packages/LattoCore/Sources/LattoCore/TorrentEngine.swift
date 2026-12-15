#if canImport(Network)
import Foundation

/// Owns the stream server and the active torrent sessions.
public final class TorrentEngine: @unchecked Sendable {
    public static let shared = TorrentEngine()

    public let server = StreamServer()
    public let cacheRoot: URL
    /// Upper bound for the stream cache; least recently used torrents are evicted.
    public var cacheLimit: Int64 = 8 * 1024 * 1024 * 1024
    private var sessions: [String: TorrentSession] = [:]
    private let lock = NSLock()

    public init(cacheRoot: URL? = nil) {
        let base = cacheRoot ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("LattoStreams", isDirectory: true)
        self.cacheRoot = base
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        server.resolve = { [weak self] hash in self?.lookup(hash) }
    }

    func lookup(_ hash: String) -> TorrentSession? {
        lock.lock(); defer { lock.unlock() }
        return sessions[hash]
    }

    /// Returns the running session for this magnet, starting it (and stopping any other) if needed.
    public func session(for magnet: MagnetLink, preferredFile: Int? = nil) -> TorrentSession {
        lock.lock()
        let hash = magnet.infoHashHex
        if let existing = sessions[hash] {
            lock.unlock()
            if let f = preferredFile { existing.selectFile(f) }
            return existing
        }
        let others = sessions
        sessions.removeAll()
        let s = TorrentSession(magnet: magnet, cacheRoot: cacheRoot, preferredFile: preferredFile)
        sessions[hash] = s
        lock.unlock()
        for o in others.values { o.stop() }
        CacheManager.evict(root: cacheRoot, limit: cacheLimit, keep: [hash])
        s.start()
        return s
    }

    /// Starts a session from the bytes of a .torrent file.
    public func session(torrentFile data: Data) throws -> TorrentSession {
        let parsed = try TorrentInfo.parseTorrentFile(data)
        PieceStore.saveInfo(parsed.info.rawInfo, directory: cacheRoot.appendingPathComponent(parsed.info.infoHashHex, isDirectory: true))
        let magnet = MagnetLink(infoHash: parsed.info.infoHash, displayName: parsed.info.name, trackers: parsed.trackers, webSeeds: parsed.webSeeds)
        return session(for: magnet)
    }

    public func stop(infoHash: String) {
        lock.lock()
        let s = sessions.removeValue(forKey: infoHash)
        lock.unlock()
        s?.stop()
    }

    public func stopAll() {
        lock.lock()
        let all = sessions
        sessions.removeAll()
        lock.unlock()
        for s in all.values { s.stop() }
    }

    public func streamURL(session: TorrentSession, file: TorrentFile) async throws -> URL {
        let port = try await server.start()
        return URL(string: "http://127.0.0.1:\(port)" + StreamServer.path(infoHash: session.infoHashHex, file: file))!
    }

    public func cacheSize() -> Int64 { CacheManager.directorySize(cacheRoot) }

    /// Deletes every cached torrent except the ones currently streaming.
    public func clearCache() {
        lock.lock()
        let active = Set(sessions.keys)
        lock.unlock()
        let items = (try? FileManager.default.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil)) ?? []
        for url in items where !active.contains(url.lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
#endif
