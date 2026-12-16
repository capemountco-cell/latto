#if canImport(Network)
import Foundation
import Network

/// A single torrent being streamed: finds peers, fetches metadata, downloads
/// pieces in play-head order and serves byte ranges to the local HTTP server.
/// All state lives on `queue`.
public final class TorrentSession: @unchecked Sendable {
    public let infoHash: Data
    public let magnet: MagnetLink
    public var infoHashHex: String { infoHash.hexString }

    let queue: DispatchQueue
    let directory: URL
    private let peerId: Data
    private var trackers: [String]
    private var webSeedURLs: [String]
    private var webSeedFailures: [String: Int] = [:]
    private var webSeedInFlight: [String: Int] = [:]

    private var info: TorrentInfo?
    private var store: PieceStore?
    private var picker: PiecePicker?
    private var metadata: MetadataAssembler?
    private var selectedFile: Int?
    private var preferredFile: Int?

    private var peers: [Int: PeerConnection] = [:]
    private var nextPeerNumber = 1
    private var known = Set<PeerAddress>()
    private var dialQueue: [PeerAddress] = []
    private var lastDialed: [PeerAddress: Double] = [:]
    private let maxPeers = 45
    private let maxConnecting = 14

    private var trackersAnswered = Set<String>()
    private var peersTried = 0
    private var peersAnswered = 0
    private var lastRescue: Double = 0
    private var udpAnnounces: [ObjectIdentifier: UDPTrackerAnnounce] = [:]
    private var nextAnnounce: [String: Double] = [:]
    private var xsFetched = false

    private struct Waiter {
        let token: Int
        let piece: Int
        let retry: () -> Void
        let fail: (Error) -> Void
    }
    private var waiters: [Waiter] = []
    private var cancelledTokens = Set<Int>()
    private var readers: [Int: (file: Int, offset: Int64, updated: Double)] = [:]
    private let idLock = NSLock()
    private var tokenCounter = 0

    private var timer: DispatchSourceTimer?
    private var started = false
    private var stopped = false
    private var haveDirty = false
    private var lastHaveSave: Double = 0
    private var bytesThisTick: Int64 = 0
    private var rate: Double = 0
    private var downloaded: Int64 = 0
    private var startedAt: Double = 0
    private var lastStats = TorrentStats()

    /// Called on the main queue.
    public var onStats: ((TorrentStats) -> Void)?
    /// Called on the main queue once the file list is known.
    public var onInfo: ((TorrentInfo) -> Void)?

    public init(magnet: MagnetLink, cacheRoot: URL, preferredFile: Int? = nil) {
        self.magnet = magnet
        self.infoHash = magnet.infoHash
        self.queue = DispatchQueue(label: "latto.session.\(magnet.infoHash.hexString.prefix(8))", qos: .userInitiated)
        self.directory = cacheRoot.appendingPathComponent(magnet.infoHash.hexString, isDirectory: true)
        var id = Data("-LT0100-".utf8)
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789".utf8)
        for _ in 0..<12 { id.append(alphabet.randomElement()!) }
        self.peerId = id
        var t = magnet.trackers.filter { $0.hasPrefix("udp://") || $0.hasPrefix("http://") || $0.hasPrefix("https://") }
        for d in MagnetLink.defaultTrackers where !t.contains(d) { t.append(d) }
        self.trackers = t
        self.webSeedURLs = magnet.webSeeds.filter { $0.hasPrefix("http") }
        self.preferredFile = preferredFile
        self.lastStats.name = magnet.displayName ?? "Torrent"
    }

    // MARK: Lifecycle

    public func start() {
        queue.async { [self] in
            guard !started else { return }
            started = true
            startedAt = now
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            // Touch the folder so cache eviction treats it as recently used.
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: directory.path)
            if let raw = PieceStore.loadInfo(directory: directory) {
                adoptInfo(raw)
            } else if let xs = magnet.exactSources.first, let url = URL(string: xs) {
                fetchTorrentFile(url)
            }
            announceAll()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: 1)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
            publish()
        }
    }

    public func stop() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            timer?.cancel()
            timer = nil
            for p in peers.values { p.close() }
            peers.removeAll()
            if let store, let picker { store.saveHave(picker.have) }
            let pending = waiters
            waiters.removeAll()
            for w in pending { w.fail(CancellationError()) }
        }
    }

    /// Chooses which file to download and stream.
    public func selectFile(_ index: Int) {
        queue.async { [self] in
            preferredFile = index
            guard let info, index < info.files.count else { return }
            selectedFile = index
            picker?.select(pieces: info.pieceRange(forFile: index))
            for p in peers.values { updateInterest(p); requestMore(p) }
            publish()
        }
    }

    /// Thread-safe snapshot of the metadata. Do not call from the session queue.
    public var currentInfo: TorrentInfo? { queue.sync { info } }

    private var now: Double { Date().timeIntervalSince1970 }

    // MARK: Metadata

    private func fetchTorrentFile(_ url: URL) {
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.setValue("Latto/1.0", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
            guard let self, let data else { return }
            self.queue.async {
                guard self.info == nil, let parsed = try? TorrentInfo.parseTorrentFile(data), parsed.info.infoHash == self.infoHash else { return }
                for t in parsed.trackers where !self.trackers.contains(t) && (t.hasPrefix("udp") || t.hasPrefix("http")) {
                    self.trackers.append(t)
                    self.nextAnnounce[t] = 0
                }
                for s in parsed.webSeeds where !self.webSeedURLs.contains(s) && s.hasPrefix("http") { self.webSeedURLs.append(s) }
                self.adoptInfo(parsed.info.rawInfo)
            }
        }.resume()
    }

    private func adoptInfo(_ raw: Data) {
        guard info == nil, let parsed = try? TorrentInfo(infoDictionary: raw, expectedHash: infoHash) else { return }
        do {
            store = try PieceStore(directory: directory, totalLength: parsed.totalLength)
        } catch {
            fail("Could not create cache file: \(error.localizedDescription)")
            return
        }
        info = parsed
        metadata = nil
        PieceStore.saveInfo(raw, directory: directory)
        let have = PieceStore.loadHave(directory: directory, count: parsed.pieceCount)
        let p = PiecePicker(pieceCount: parsed.pieceCount, pieceLength: parsed.pieceLength, totalLength: parsed.totalLength, have: have)
        picker = p
        let fileIndex = preferredFile.flatMap { $0 < parsed.files.count ? $0 : nil } ?? parsed.defaultStreamFile?.index ?? 0
        selectedFile = fileIndex
        p.select(pieces: parsed.pieceRange(forFile: fileIndex))
        lastStats.name = parsed.name
        for peer in peers.values {
            if let raw = peer.rawBitfield { peer.bitfield = Bitfield(data: raw, count: parsed.pieceCount) }
            if peer.bitfield == nil { peer.bitfield = Bitfield(count: parsed.pieceCount) }
            for h in peer.pendingHaves { peer.bitfield?[h] = true }
            peer.pendingHaves.removeAll()
            updateInterest(peer)
            requestMore(peer)
        }
        fillWebSeeds()
        let callback = onInfo
        DispatchQueue.main.async { callback?(parsed) }
        publish()
    }

    // MARK: Peers

    private func addPeers(_ list: [PeerAddress]) {
        for a in list where !known.contains(a) {
            known.insert(a)
            dialQueue.append(a)
        }
        dialMore()
    }

    private func dialMore() {
        guard !stopped else { return }
        let connecting = peers.values.filter { !$0.handshaken }.count
        var budget = min(maxPeers - peers.count, maxConnecting - connecting)
        if dialQueue.isEmpty && peers.count < 8 {
            // Retry peers we gave up on a while ago.
            let t = now
            dialQueue = known.filter { addr in
                !peers.values.contains { $0.address == addr } && t - (lastDialed[addr] ?? 0) > 60
            }.shuffled()
        }
        while budget > 0, !dialQueue.isEmpty {
            let addr = dialQueue.removeFirst()
            if peers.values.contains(where: { $0.address == addr }) { continue }
            lastDialed[addr] = now
            let n = nextPeerNumber
            nextPeerNumber += 1
            guard let conn = PeerConnection(id: n, address: addr, session: self) else { continue }
            peersTried += 1
            peers[n] = conn
            conn.start(on: queue, handshake: Handshake(infoHash: infoHash, peerId: peerId).encoded())
            budget -= 1
        }
    }

    func peerDidHandshake(_ peer: PeerConnection) {
        peersAnswered += 1
        if peer.supportsExtensions {
            peer.send(.extended(id: 0, payload: ExtensionProtocol.ourHandshake(metadataSize: info?.rawInfo.count)))
        }
        if let info { peer.bitfield = Bitfield(count: info.pieceCount) }
        peer.amInterested = true
        peer.send(.interested)
    }

    func peerDidClose(_ peer: PeerConnection) {
        peers[peer.id] = nil
        picker?.release(peer: peer.id)
        if !stopped { dialMore() }
    }

    func handle(_ message: PeerMessage, from peer: PeerConnection) {
        switch message {
        case .keepAlive, .interested, .notInterested, .cancel, .port, .unknown:
            break
        case .request:
            break // Leech-only: we never unchoke anyone.
        case .choke:
            peer.peerChoking = true
            picker?.release(peer: peer.id)
            peer.pending.removeAll()
        case .unchoke:
            peer.peerChoking = false
            requestMore(peer)
        case .have(let i):
            if info != nil {
                peer.bitfield?[i] = true
                if !peer.amInterested { updateInterest(peer) }
                requestMore(peer)
            } else {
                peer.pendingHaves.append(i)
            }
        case .bitfield(let d):
            if let info {
                peer.bitfield = Bitfield(data: d, count: info.pieceCount)
                updateInterest(peer)
                requestMore(peer)
            } else {
                peer.rawBitfield = d
            }
        case .haveAll:
            peer.haveAll = true
            requestMore(peer)
        case .haveNone:
            break
        case .piece(let index, let begin, let block):
            handleBlock(peer: peer, index: index, begin: begin, block: block)
        case .extended(let id, let payload):
            handleExtended(peer: peer, id: id, payload: payload)
        }
    }

    private func handleExtended(peer: PeerConnection, id: UInt8, payload: Data) {
        if id == 0 {
            guard let hs = ExtensionProtocol.parseHandshake(payload) else { return }
            peer.extensionIds = hs.messageIds
            peer.client = hs.client
            if let q = hs.requestQueue { peer.maxPipeline = max(8, min(q, 64)) }
            if info == nil, metadata == nil, let size = hs.metadataSize, hs.messageIds["ut_metadata"] != nil {
                metadata = MetadataAssembler(totalSize: size, infoHash: infoHash)
            }
            requestMetadata()
        } else if id == ExtensionProtocol.metadataId {
            guard let msg = ExtensionProtocol.parseMetadataMessage(payload) else { return }
            switch msg {
            case .data(let piece, _, let data):
                if info == nil, var m = metadata {
                    let full = m.receive(piece: piece, data: data)
                    metadata = m
                    if let full { adoptInfo(full) }
                }
            case .reject(let piece):
                metadata?.reset(piece: piece)
            case .request(let piece):
                serveMetadata(piece: piece, to: peer)
            }
        } else if id == ExtensionProtocol.pexId {
            addPeers(ExtensionProtocol.parsePex(payload))
        }
    }

    private func serveMetadata(piece: Int, to peer: PeerConnection) {
        guard let theirId = peer.extensionIds["ut_metadata"] else { return }
        guard let raw = info?.rawInfo else {
            peer.send(.extended(id: theirId, payload: BEncoder.encode(.dict(["msg_type": .int(2), "piece": .int(Int64(piece))]))))
            return
        }
        let start = piece * ExtensionProtocol.metadataPieceSize
        guard start >= 0, start < raw.count else { return }
        let end = min(raw.count, start + ExtensionProtocol.metadataPieceSize)
        var payload = BEncoder.encode(.dict(["msg_type": .int(1), "piece": .int(Int64(piece)), "total_size": .int(Int64(raw.count))]))
        payload.append(raw.subdata(in: start..<end))
        peer.send(.extended(id: theirId, payload: payload))
    }

    private func requestMetadata() {
        guard info == nil, var m = metadata else { return }
        let capable = peers.values.filter { $0.handshaken && $0.extensionIds["ut_metadata"] != nil }
        guard !capable.isEmpty else { return }
        let wanted = m.piecesToRequest(now: now, limit: max(4, capable.count * 2))
        metadata = m
        for (i, piece) in wanted.enumerated() {
            let peer = capable[i % capable.count]
            peer.send(.extended(id: peer.extensionIds["ut_metadata"]!, payload: ExtensionProtocol.metadataRequest(piece: piece)))
        }
    }

    private func updateInterest(_ peer: PeerConnection) {
        guard let picker else { return }
        let interesting = picker.isInteresting(peerHas: peer.has)
        if interesting && !peer.amInterested {
            peer.amInterested = true
            peer.send(.interested)
        } else if !interesting && peer.amInterested && picker.wantedComplete {
            peer.amInterested = false
            peer.send(.notInterested)
        }
    }

    private func requestMore(_ peer: PeerConnection) {
        guard let picker, peer.handshaken, !peer.peerChoking, !peer.closed else { return }
        let room = peer.maxPipeline - peer.pending.count
        guard room > 4 || peer.pending.isEmpty else { return }
        let reqs = picker.nextRequests(peer: peer.id, peerHas: peer.has, max: room, now: now)
        for r in reqs {
            peer.pending.insert(PeerConnection.key(piece: r.piece, begin: r.begin))
            peer.send(.request(index: r.piece, begin: r.begin, length: r.length))
        }
    }

    private func handleBlock(peer: PeerConnection, index: Int, begin: Int, block: Data) {
        peer.pending.remove(PeerConnection.key(piece: index, begin: begin))
        bytesThisTick += Int64(block.count)
        downloaded += Int64(block.count)
        if let picker, let full = picker.blockReceived(piece: index, begin: begin, data: block) {
            verifyAndStore(piece: index, data: full)
        }
        requestMore(peer)
    }

    private func verifyAndStore(piece: Int, data: Data) {
        guard let info, let store, let picker, !picker.have[piece] else { return }
        guard SHA1Hash.hash(data) == info.pieceHashes[piece] else {
            picker.pieceFailed(piece)
            return
        }
        do {
            try store.write(data, at: info.pieceOffset(piece))
        } catch {
            picker.pieceFailed(piece)
            fail("Storage is full or unavailable.")
            return
        }
        picker.pieceVerified(piece)
        haveDirty = true
        for p in peers.values where p.handshaken { p.send(.have(piece)) }
        let ready = waiters.filter { $0.piece == piece }
        waiters.removeAll { $0.piece == piece }
        for w in ready { w.retry() }
    }

    // MARK: Web seeds

    private func fillWebSeeds() {
        guard let info, let picker, !stopped else { return }
        for base in webSeedURLs where (webSeedFailures[base] ?? 0) < 6 {
            while (webSeedInFlight[base] ?? 0) < 3, let piece = picker.claimPieceForWebSeed(now: now) {
                webSeedInFlight[base, default: 0] += 1
                WebSeedFetcher.fetch(base: base, info: info, piece: piece) { [weak self] result in
                    guard let self else { return }
                    self.queue.async {
                        self.webSeedInFlight[base, default: 1] -= 1
                        switch result {
                        case .success(let data):
                            self.webSeedFailures[base] = 0
                            self.bytesThisTick += Int64(data.count)
                            self.downloaded += Int64(data.count)
                            if picker.webSeedFinished(piece: piece) {
                                self.verifyAndStore(piece: piece, data: data)
                                if !picker.have[piece] { picker.webSeedFailed(piece: piece) }
                            }
                        case .failure:
                            self.webSeedFailures[base, default: 0] += 1
                            picker.webSeedFailed(piece: piece)
                        }
                        self.fillWebSeeds()
                    }
                }
            }
        }
    }

    // MARK: Trackers

    private func announceAll() {
        for t in trackers { nextAnnounce[t] = 0 }
        announceDue()
    }

    private func announceDue() {
        guard !stopped else { return }
        let t = now
        let left = info.map { $0.totalLength } ?? magnet.exactLength ?? 1_000_000_000
        for tracker in trackers where (nextAnnounce[tracker] ?? 0) <= t {
            nextAnnounce[tracker] = t + 300
            let handle: (Result<AnnounceResult, Error>) -> Void = { [weak self] result in
                guard let self else { return }
                self.queue.async {
                    switch result {
                    case .success(let r):
                        self.trackersAnswered.insert(tracker)
                        let interval = Double(min(max(r.interval, 120), 1800))
                        self.nextAnnounce[tracker] = self.now + (self.peers.count < 5 ? 90 : interval)
                        self.addPeers(r.peers)
                    case .failure:
                        self.nextAnnounce[tracker] = self.now + 240
                    }
                }
            }
            if tracker.hasPrefix("udp://"), let url = URL(string: tracker) {
                guard let a = UDPTrackerAnnounce(url: url, queue: queue, infoHash: infoHash, peerId: peerId, downloaded: downloaded, left: left) else { continue }
                let key = ObjectIdentifier(a)
                udpAnnounces[key] = a
                a.start { [weak self] result in
                    self?.udpAnnounces[key] = nil
                    handle(result)
                }
            } else if tracker.hasPrefix("http") {
                HTTPTrackerAnnounce.announce(base: tracker, infoHash: infoHash, peerId: peerId, downloaded: downloaded, left: left, completion: handle)
            }
        }
    }

    // MARK: Timer

    private func tick() {
        guard !stopped else { return }
        let t = now
        rate = rate * 0.6 + Double(bytesThisTick) * 0.4
        bytesThisTick = 0

        for p in peers.values {
            if !p.handshaken && t - p.createdAt > 12 { p.close(); continue }
            if t - p.lastDataAt > 120 { p.close(); continue }
        }
        if let picker {
            picker.expire(now: t)
            for p in peers.values where !p.pending.isEmpty {
                p.pending = p.pending.filter { picker.isRequested(piece: Int($0 >> 32), begin: Int($0 & 0xffff_ffff), by: p.id) }
            }
            for p in peers.values { requestMore(p) }
            fillWebSeeds()
            if haveDirty && t - lastHaveSave > 5, let store {
                store.saveHave(picker.have)
                haveDirty = false
                lastHaveSave = t
            }
        } else {
            requestMetadata()
        }
        // Drop readers whose HTTP connection went quiet.
        for (id, r) in readers where t - r.updated > 120 {
            readers[id] = nil
            picker?.removeReader(id)
        }
        rescueIfStuck()
        dialMore()
        announceDue()
        publish()
    }

    /// Nobody connected: every 15 s retry every known peer (not only ones idle for a
    /// minute) and ask all trackers again, so a Wi-Fi hiccup or a Mac waking from
    /// sleep doesn't leave the stream waiting for a minute or more.
    private func rescueIfStuck(force: Bool = false) {
        let t = now
        let connected = peers.values.contains { $0.handshaken }
        guard force || (!connected && t - startedAt > 10 && t - lastRescue >= 15) else { return }
        lastRescue = t
        let busy = Set(peers.values.map(\.address))
        dialQueue = known.filter { !busy.contains($0) }.shuffled()
        for tr in trackers { nextAnnounce[tr] = min(nextAnnounce[tr] ?? 0, t) }
    }

    /// The device's network changed (Wi-Fi rejoined, Mac woke up): connections made
    /// on the old network are dead, so drop quiet ones and start over at once.
    public func networkChanged() {
        queue.async { [self] in
            guard started, !stopped else { return }
            let t = now
            for p in peers.values where !p.handshaken || t - p.lastDataAt > 5 { p.close() }
            rescueIfStuck(force: true)
            dialMore()
            announceDue()
        }
    }

    private func fail(_ message: String) {
        lastStats.phase = .failed(message)
        publishStats(lastStats)
    }

    private func publish() {
        var s = lastStats
        if case .failed = s.phase { publishStats(s); return }
        s.downloadRate = rate
        s.connectedPeers = peers.values.filter { $0.handshaken }.count
        s.knownPeers = known.count
        s.trackersAnswered = trackersAnswered.count
        s.trackersTotal = trackers.count
        s.peersTried = peersTried
        s.peersAnswered = peersAnswered
        s.activeWebSeeds = webSeedInFlight.values.filter { $0 > 0 }.count
        s.downloadedBytes = downloaded
        s.selectedFile = selectedFile
        if let info, let picker, let fileIndex = selectedFile {
            let file = info.files[fileIndex]
            let range = info.pieceRange(forFile: fileIndex)
            s.fileProgress = range.isEmpty ? 1 : Double(picker.wantedHaveCount) / Double(range.count)
            s.metadataProgress = 1
            let readerOffset = readers.values.max(by: { $0.updated < $1.updated })?.offset ?? 0
            s.bufferedAhead = contiguousBytes(info: info, picker: picker, file: file, from: readerOffset)
            let head = range.lowerBound
            s.headReady = range.isEmpty || picker.have[head]
            s.headProgress = range.isEmpty ? 1 : picker.pieceFraction(head)
            s.headBytes = range.isEmpty ? 0 : Int64(picker.pieceSize(head))
            if picker.wantedComplete { s.phase = .complete }
            else if s.headReady { s.phase = .streaming }
            else { s.phase = .buffering }
        } else {
            s.metadataProgress = metadata?.progress ?? 0
            s.phase = (s.connectedPeers > 0 || metadata != nil) ? .fetchingMetadata : .connecting
        }
        lastStats = s
        publishStats(s)
    }

    private func publishStats(_ s: TorrentStats) {
        let callback = onStats
        DispatchQueue.main.async { callback?(s) }
    }

    private func contiguousBytes(info: TorrentInfo, picker: PiecePicker, file: TorrentFile, from offset: Int64) -> Int64 {
        guard file.length > 0, offset < file.length else { return 0 }
        var abs = file.offset + offset
        let end = file.offset + file.length
        var p = info.pieceIndex(forOffset: abs)
        while abs < end, p < info.pieceCount, picker.have[p] {
            abs = info.pieceOffset(p) + Int64(info.pieceSize(p))
            p += 1
        }
        return max(0, min(abs, end) - (file.offset + offset))
    }

    // MARK: Reading (used by StreamServer)

    func makeToken() -> Int {
        idLock.lock(); defer { idLock.unlock() }
        tokenCounter += 1
        return tokenCounter
    }

    public func openReader(file: Int, offset: Int64) -> Int {
        let id = makeToken()
        updateReader(id, file: file, offset: offset)
        return id
    }

    public func updateReader(_ id: Int, file: Int, offset: Int64) {
        queue.async { [self] in
            readers[id] = (file, offset, now)
            if let info, file < info.files.count {
                picker?.setReader(id, piece: info.pieceIndex(forOffset: info.files[file].offset + offset))
            }
        }
    }

    public func closeReader(_ id: Int) {
        queue.async { [self] in
            readers[id] = nil
            picker?.removeReader(id)
        }
    }

    /// Returns up to `maxLength` bytes of a file starting at `offset`, waiting for
    /// the piece to arrive if needed. Returns empty data at end of file.
    public func read(file: Int, offset: Int64, maxLength: Int) async throws -> Data {
        let token = makeToken()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                self.queue.async { self.serveRead(token: token, file: file, offset: offset, maxLength: maxLength, cont: cont) }
            }
        } onCancel: {
            self.queue.async { self.cancelRead(token) }
        }
    }

    private func cancelRead(_ token: Int) {
        if let i = waiters.firstIndex(where: { $0.token == token }) {
            let w = waiters.remove(at: i)
            w.fail(CancellationError())
        } else {
            cancelledTokens.insert(token)
        }
    }

    private func serveRead(token: Int, file: Int, offset: Int64, maxLength: Int, cont: CheckedContinuation<Data, Error>) {
        if cancelledTokens.remove(token) != nil || stopped { cont.resume(throwing: CancellationError()); return }
        guard let info, let store, let picker, file < info.files.count else {
            cont.resume(throwing: TorrentInfoError.invalid("metadata not ready"))
            return
        }
        let f = info.files[file]
        guard offset < f.length else { cont.resume(returning: Data()); return }
        let abs = f.offset + offset
        let piece = info.pieceIndex(forOffset: abs)
        if picker.have[piece] {
            let fileEnd = f.offset + f.length
            var available = info.pieceOffset(piece) + Int64(info.pieceSize(piece))
            var p = piece + 1
            let wantEnd = min(fileEnd, abs + Int64(maxLength))
            while available < wantEnd, p < info.pieceCount, picker.have[p] {
                available = info.pieceOffset(p) + Int64(info.pieceSize(p))
                p += 1
            }
            let end = min(wantEnd, available)
            do {
                cont.resume(returning: try store.read(at: abs, length: Int(end - abs)))
            } catch {
                cont.resume(throwing: error)
            }
        } else {
            waiters.append(Waiter(token: token, piece: piece,
                                  retry: { [weak self] in self?.serveRead(token: token, file: file, offset: offset, maxLength: maxLength, cont: cont) },
                                  fail: { cont.resume(throwing: $0) }))
            // The play-head moved: hand out requests for it straight away.
            for p in peers.values { requestMore(p) }
            fillWebSeeds()
        }
    }
}
#endif
