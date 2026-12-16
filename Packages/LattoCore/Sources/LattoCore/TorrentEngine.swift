#if canImport(Network)
import Foundation
import Network

/// Owns the stream server and the active torrent sessions.
public final class TorrentEngine: @unchecked Sendable {
    public static let shared = TorrentEngine()

    public let server = StreamServer()
    public let cacheRoot: URL
    /// Upper bound for the stream cache; least recently used torrents are evicted.
    public var cacheLimit: Int64 = 8 * 1024 * 1024 * 1024
    private var sessions: [String: TorrentSession] = [:]
    private var holds: [ObjectIdentifier: Int] = [:]
    private let lock = NSLock()
    private let pathMonitor = NWPathMonitor()
    private var lastPathKey: String?

    public init(cacheRoot: URL? = nil) {
        let base = cacheRoot ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("LattoStreams", isDirectory: true)
        self.cacheRoot = base
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        server.resolve = { [weak self] hash in self?.lookup(hash) }
        // Wi-Fi rejoined, a different network, a Mac waking from sleep: peer
        // connections from before are dead, so tell running sessions to start over.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let key = "\(path.status)|" + path.availableInterfaces.map(\.name).joined(separator: ",")
            let changed = self.lastPathKey != nil && self.lastPathKey != key
            self.lastPathKey = key
            guard changed, path.status == .satisfied else { return }
            self.networkChanged()
        }
        pathMonitor.start(queue: DispatchQueue(label: "latto.path"))
    }

    /// Restarts peer discovery in running sessions. Also called by the app when a Mac
    /// wakes from sleep or the iPhone app returns to the foreground.
    public func networkChanged() {
        lock.lock()
        let running = Array(sessions.values)
        lock.unlock()
        for s in running { s.networkChanged() }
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

    /// A screen that plays a session holds it; the last release stops it, unless a
    /// newer session already replaced it.
    public func hold(_ session: TorrentSession) {
        lock.lock(); defer { lock.unlock() }
        holds[ObjectIdentifier(session), default: 0] += 1
    }

    public func release(_ session: TorrentSession) {
        lock.lock()
        let key = ObjectIdentifier(session)
        let left = (holds[key] ?? 1) - 1
        if left > 0 {
            holds[key] = left
            lock.unlock()
            return
        }
        holds[key] = nil
        let hash = session.infoHashHex
        let isCurrent = sessions[hash] === session
        if isCurrent { sessions[hash] = nil }
        lock.unlock()
        if isCurrent {
            session.stop()
            server.dropRemuxers(infoHash: hash)
        }
    }

    public func stop(infoHash: String) {
        lock.lock()
        let s = sessions.removeValue(forKey: infoHash)
        lock.unlock()
        s?.stop()
        server.dropRemuxers(infoHash: infoHash)
    }

    public func stopAll() {
        lock.lock()
        let all = sessions
        sessions.removeAll()
        lock.unlock()
        for s in all.values { s.stop() }
    }

    /// Where a player on this device, and an AirPlay receiver on the same network, can fetch a stream.
    public struct StreamURLs: Sendable, Equatable {
        public var local: URL
        public var network: URL?
        /// True when the file is a Matroska file served as HLS.
        public var isHLS: Bool
    }

    public func streamURL(session: TorrentSession, file: TorrentFile) async throws -> URL {
        let port = try await server.start()
        return URL(string: "http://127.0.0.1:\(port)" + server.path(infoHash: session.infoHashHex, file: file))!
    }

    /// Direct file URLs (for AVPlayer-native files and VLC).
    public func streamURLs(session: TorrentSession, file: TorrentFile) async throws -> StreamURLs {
        let port = try await server.start()
        let path = server.path(infoHash: session.infoHashHex, file: file)
        return StreamURLs(local: URL(string: "http://127.0.0.1:\(port)" + path)!,
                          network: StreamServer.lanAddress().flatMap { URL(string: "http://\($0):\(port)" + path) },
                          isHLS: false)
    }

    /// Repackages a Matroska file as HLS so AVPlayer (and AirPlay) can play it.
    /// Throws if the codecs or layout are not supported; play it with VLC then.
    public func hlsURLs(session: TorrentSession, file: TorrentFile) async throws -> StreamURLs {
        let port = try await server.start()
        let key = "\(session.infoHashHex)/\(file.index)"
        if server.remuxer(key) == nil {
            let source = SessionByteSource(session: session, file: file)
            let remuxer = try await HLSRemuxer.prepare(source: source)
            server.setRemuxer(remuxer, for: key)
        }
        let path = server.hlsPath(infoHash: session.infoHashHex, file: file)
        return StreamURLs(local: URL(string: "http://127.0.0.1:\(port)" + path)!,
                          network: StreamServer.lanAddress().flatMap { URL(string: "http://\($0):\(port)" + path) },
                          isHLS: true)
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

/// Reads a torrent file for the remuxer, steering downloads to wherever it reads.
final class SessionByteSource: ByteSource, @unchecked Sendable {
    let session: TorrentSession
    let file: TorrentFile
    let length: Int64
    private let reader: Int

    init(session: TorrentSession, file: TorrentFile) {
        self.session = session
        self.file = file
        self.length = file.length
        self.reader = session.openReader(file: file.index, offset: 0)
    }

    deinit { session.closeReader(reader) }

    func read(offset: Int64, length want: Int) async throws -> Data {
        var out = Data()
        var pos = offset
        let end = min(self.length, offset + Int64(want))
        session.updateReader(reader, file: file.index, offset: offset)
        while pos < end {
            try Task.checkCancellation()
            let chunk = try await session.read(file: file.index, offset: pos, maxLength: Int(end - pos))
            if chunk.isEmpty { break }
            out.append(chunk)
            pos += Int64(chunk.count)
        }
        return out
    }
}
#endif
