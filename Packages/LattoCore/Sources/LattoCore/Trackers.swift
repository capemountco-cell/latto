#if canImport(Network)
import Foundation
import Network

/// One BEP 15 UDP tracker announce (connect, then announce), with one resend and a deadline.
final class UDPTrackerAnnounce {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let infoHash: Data
    private let peerId: Data
    private let left: Int64
    private let downloaded: Int64
    private var transactionId: UInt32 = 0
    private var connectionId: UInt64?
    private var finished = false
    private var completion: ((Result<AnnounceResult, Error>) -> Void)?

    init?(url: URL, queue: DispatchQueue, infoHash: Data, peerId: Data, downloaded: Int64, left: Int64) {
        guard let host = url.host, let p = url.port, let port = NWEndpoint.Port(rawValue: UInt16(p)) else { return nil }
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .udp)
        self.queue = queue
        self.infoHash = infoHash
        self.peerId = peerId
        self.left = left
        self.downloaded = downloaded
    }

    func start(completion: @escaping (Result<AnnounceResult, Error>) -> Void) {
        self.completion = completion
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.sendConnect()
            case .failed(let e): self.finish(.failure(e))
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, !self.finished else { return }
            if self.connectionId == nil { self.sendConnect() } else { self.sendAnnounce() }
        }
        queue.asyncAfter(deadline: .now() + 12) { [weak self] in self?.finish(.failure(TrackerError.timeout)) }
    }

    private func sendConnect() {
        transactionId = UInt32.random(in: 1...UInt32.max)
        connection.send(content: TrackerProtocol.udpConnectRequest(transactionId: transactionId), completion: .contentProcessed { _ in })
        receive()
    }

    private func sendAnnounce() {
        guard let cid = connectionId else { return }
        transactionId = UInt32.random(in: 1...UInt32.max)
        let packet = TrackerProtocol.udpAnnounceRequest(connectionId: cid, transactionId: transactionId, infoHash: infoHash, peerId: peerId,
                                                        downloaded: downloaded, left: left, event: 2,
                                                        key: UInt32.random(in: 1...UInt32.max), port: 6881)
        connection.send(content: packet, completion: .contentProcessed { _ in })
        receive()
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self, !self.finished else { return }
            if let error { self.finish(.failure(error)); return }
            guard let data else { return }
            if self.connectionId == nil {
                if let cid = try? TrackerProtocol.parseUDPConnectResponse(data, transactionId: self.transactionId) {
                    self.connectionId = cid
                    self.sendAnnounce()
                }
            } else {
                do {
                    let r = try TrackerProtocol.parseUDPAnnounceResponse(data, transactionId: self.transactionId)
                    self.finish(.success(r))
                } catch {
                    if case TrackerError.failure = error { self.finish(.failure(error)) }
                }
            }
        }
    }

    private func finish(_ result: Result<AnnounceResult, Error>) {
        guard !finished else { return }
        finished = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        completion?(result)
        completion = nil
    }
}

enum HTTPTrackerAnnounce {
    static func announce(base: String, infoHash: Data, peerId: Data, downloaded: Int64, left: Int64,
                         completion: @escaping (Result<AnnounceResult, Error>) -> Void) {
        guard let url = TrackerProtocol.announceURL(base: base, infoHash: infoHash, peerId: peerId, port: 6881,
                                                    downloaded: downloaded, left: left, event: "started") else {
            completion(.failure(TrackerError.unsupported))
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Latto/1.0", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: req) { data, _, error in
            if let error { completion(.failure(error)); return }
            guard let data else { completion(.failure(TrackerError.malformed)); return }
            completion(Result { try TrackerProtocol.parseHTTPResponse(data) })
        }.resume()
    }
}

/// Downloads whole pieces from a BEP 19 HTTP web seed.
enum WebSeedFetcher {
    static func fetch(base: String, info: TorrentInfo, piece: Int, completion: @escaping (Result<Data, Error>) -> Void) {
        let segments = WebSeedMapper.segments(info: info, piece: piece)
        var collected = Data()
        func next(_ i: Int) {
            if i == segments.count { completion(.success(collected)); return }
            let seg = segments[i]
            guard let url = WebSeedMapper.url(base: base, info: info, file: info.files[seg.fileIndex]) else {
                completion(.failure(TrackerError.unsupported)); return
            }
            var req = URLRequest(url: url, timeoutInterval: 20)
            req.setValue("bytes=\(seg.fileOffset)-\(seg.fileOffset + Int64(seg.length) - 1)", forHTTPHeaderField: "Range")
            req.setValue("Latto/1.0", forHTTPHeaderField: "User-Agent")
            URLSession.shared.dataTask(with: req) { data, response, error in
                if let error { completion(.failure(error)); return }
                guard let http = response as? HTTPURLResponse, let data else { completion(.failure(TrackerError.malformed)); return }
                if http.statusCode == 206, data.count == seg.length {
                    collected.append(data)
                } else if http.statusCode == 200, data.count >= Int(seg.fileOffset) + seg.length {
                    collected.append(data.subdata(in: Int(seg.fileOffset)..<(Int(seg.fileOffset) + seg.length)))
                } else {
                    completion(.failure(TrackerError.failure("web seed HTTP \(http.statusCode)"))); return
                }
                next(i + 1)
            }.resume()
        }
        next(0)
    }
}
#endif
