#if canImport(Network)
import Foundation
import Network

/// Asks public trackers, right now, how many people are seeding each torrent (a
/// BEP 15 scrape). One UDP packet covers up to 70 torrents, so checking a whole page
/// of search results takes one round trip per tracker, about a second.
public enum SwarmProbe {
    /// Trackers that answer scrapes reliably. Most public torrents are on them.
    public static let trackers = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://exodus.desync.com:6969/announce",
        "udp://open.demonii.com:1337/announce",
    ]

    /// Seeders and leechers per info-hash (lower-case hex). Hashes no tracker answered
    /// for are left out. Each tracker gets `timeout` seconds; they are asked together,
    /// and the largest count from any of them is kept.
    public static func check(_ hexHashes: [String], timeout: TimeInterval = 4) async -> [String: SwarmCount] {
        let hashes = Array(Set(hexHashes.map { $0.lowercased() })).compactMap { h -> (String, Data)? in
            guard h.count == 40, let d = Data(hexString: h) else { return nil }
            return (h, d)
        }
        guard !hashes.isEmpty else { return [:] }
        let batches = stride(from: 0, to: hashes.count, by: TrackerProtocol.maxScrapeHashes).map {
            Array(hashes[$0..<min($0 + TrackerProtocol.maxScrapeHashes, hashes.count)])
        }
        return await withTaskGroup(of: [String: SwarmCount].self) { group in
            for tracker in trackers {
                guard let url = URL(string: tracker) else { continue }
                for batch in batches {
                    group.addTask {
                        let counts = await scrape(url: url, hashes: batch.map(\.1), timeout: timeout)
                        var out: [String: SwarmCount] = [:]
                        for (i, c) in counts.enumerated() where i < batch.count { out[batch[i].0] = c }
                        return out
                    }
                }
            }
            var best: [String: SwarmCount] = [:]
            for await part in group {
                for (h, c) in part {
                    if let old = best[h] {
                        best[h] = SwarmCount(seeders: max(old.seeders, c.seeders), leechers: max(old.leechers, c.leechers),
                                             completed: max(old.completed, c.completed))
                    } else {
                        best[h] = c
                    }
                }
            }
            return best
        }
    }

    static func scrape(url: URL, hashes: [Data], timeout: TimeInterval) async -> [SwarmCount] {
        await withCheckedContinuation { cont in
            guard let s = UDPTrackerScrape(url: url, hashes: hashes, timeout: timeout) else {
                cont.resume(returning: [])
                return
            }
            s.start { cont.resume(returning: $0) }
        }
    }
}

/// One scrape: connect, then scrape, with one resend and a deadline. Always calls
/// back exactly once, with an empty list on any failure.
final class UDPTrackerScrape {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "latto.scrape")
    private let hashes: [Data]
    private let timeout: TimeInterval
    private var transactionId: UInt32 = 0
    private var connectionId: UInt64?
    private var finished = false
    private var completion: (([SwarmCount]) -> Void)?
    private var keepAlive: UDPTrackerScrape?

    init?(url: URL, hashes: [Data], timeout: TimeInterval) {
        guard let host = url.host, let p = url.port, let port = NWEndpoint.Port(rawValue: UInt16(p)) else { return nil }
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .udp)
        self.hashes = hashes
        self.timeout = timeout
    }

    func start(completion: @escaping ([SwarmCount]) -> Void) {
        self.completion = completion
        keepAlive = self
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.sendConnect()
            case .failed, .cancelled: self.finish([])
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout * 0.5) { [weak self] in
            guard let self, !self.finished else { return }
            if self.connectionId == nil { self.sendConnect() } else { self.sendScrape() }
        }
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish([]) }
    }

    private func sendConnect() {
        transactionId = UInt32.random(in: 1...UInt32.max)
        connection.send(content: TrackerProtocol.udpConnectRequest(transactionId: transactionId), completion: .contentProcessed { _ in })
        receive()
    }

    private func sendScrape() {
        guard let cid = connectionId else { return }
        transactionId = UInt32.random(in: 1...UInt32.max)
        let packet = TrackerProtocol.udpScrapeRequest(connectionId: cid, transactionId: transactionId, infoHashes: hashes)
        connection.send(content: packet, completion: .contentProcessed { _ in })
        receive()
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, !self.finished else { return }
            if error != nil { self.finish([]); return }
            guard let data else { return }
            if self.connectionId == nil {
                if let cid = try? TrackerProtocol.parseUDPConnectResponse(data, transactionId: self.transactionId) {
                    self.connectionId = cid
                    self.sendScrape()
                }
            } else if let counts = try? TrackerProtocol.parseUDPScrapeResponse(data, transactionId: self.transactionId, count: self.hashes.count) {
                self.finish(counts)
            }
        }
    }

    private func finish(_ counts: [SwarmCount]) {
        guard !finished else { return }
        finished = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        let c = completion
        completion = nil
        keepAlive = nil
        c?(counts)
    }
}
#endif
