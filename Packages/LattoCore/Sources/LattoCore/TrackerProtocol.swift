import Foundation

public struct AnnounceResult: Equatable {
    public var interval: Int
    public var peers: [PeerAddress]
    public var seeders: Int?
    public var leechers: Int?
}

public enum TrackerError: Error, Equatable {
    case failure(String)
    case malformed
    case unsupported
    case timeout
}

public enum TrackerProtocol {
    /// Percent-encodes raw bytes for info_hash / peer_id query parameters.
    public static func urlEncodeBytes(_ data: Data) -> String {
        var s = ""
        for b in data {
            switch b {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E:
                s.append(Character(UnicodeScalar(b)))
            default:
                s += String(format: "%%%02X", b)
            }
        }
        return s
    }

    public static func announceURL(base: String, infoHash: Data, peerId: Data, port: UInt16, downloaded: Int64, left: Int64, event: String?) -> URL? {
        var s = base
        s += base.contains("?") ? "&" : "?"
        s += "info_hash=\(urlEncodeBytes(infoHash))&peer_id=\(urlEncodeBytes(peerId))"
        s += "&port=\(port)&uploaded=0&downloaded=\(downloaded)&left=\(left)&compact=1&numwant=80"
        if let e = event { s += "&event=\(e)" }
        return URL(string: s)
    }

    public static func parseHTTPResponse(_ data: Data) throws -> AnnounceResult {
        let v = try BDecoder.decodePrefix(data).0
        if let reason = v["failure reason"]?.string { throw TrackerError.failure(reason) }
        var peers: [PeerAddress] = []
        if let compact = v["peers"]?.data {
            peers = PeerAddress.parseCompact(compact)
        } else if let list = v["peers"]?.list {
            for p in list {
                if let ip = p["ip"]?.string, let port = p["port"]?.int, port > 0, port < 65536 {
                    peers.append(PeerAddress(host: ip, port: UInt16(port)))
                }
            }
        }
        if let p6 = v["peers6"]?.data { peers += PeerAddress.parseCompact6(p6) }
        let interval = Int(v["interval"]?.int ?? 1800)
        return AnnounceResult(interval: max(60, interval), peers: peers,
                              seeders: v["complete"]?.int.map { Int($0) }, leechers: v["incomplete"]?.int.map { Int($0) })
    }

    // MARK: UDP tracker protocol (BEP 15)

    public static let udpProtocolId: UInt64 = 0x41727101980

    public static func udpConnectRequest(transactionId: UInt32) -> Data {
        var d = Data()
        BigEndian.put64(udpProtocolId, &d)
        BigEndian.put32(0, &d)
        BigEndian.put32(transactionId, &d)
        return d
    }

    public static func parseUDPConnectResponse(_ data: Data, transactionId: UInt32) throws -> UInt64 {
        let b = [UInt8](data)
        guard b.count >= 16 else { throw TrackerError.malformed }
        let action = BigEndian.u32(b, 0)
        guard BigEndian.u32(b, 4) == transactionId else { throw TrackerError.malformed }
        if action == 3 { throw TrackerError.failure(String(decoding: b[8...], as: UTF8.self)) }
        guard action == 0 else { throw TrackerError.malformed }
        return BigEndian.u64(b, 8)
    }

    public static func udpAnnounceRequest(connectionId: UInt64, transactionId: UInt32, infoHash: Data, peerId: Data,
                                          downloaded: Int64, left: Int64, event: UInt32, key: UInt32, port: UInt16) -> Data {
        var d = Data()
        BigEndian.put64(connectionId, &d)
        BigEndian.put32(1, &d)
        BigEndian.put32(transactionId, &d)
        d.append(infoHash)
        d.append(peerId)
        BigEndian.put64(UInt64(max(0, downloaded)), &d)
        BigEndian.put64(UInt64(max(0, left)), &d)
        BigEndian.put64(0, &d)
        BigEndian.put32(event, &d)
        BigEndian.put32(0, &d)          // IP: default
        BigEndian.put32(key, &d)
        BigEndian.put32(UInt32(bitPattern: -1), &d) // num_want: default
        BigEndian.put16(port, &d)
        return d
    }

    public static func parseUDPAnnounceResponse(_ data: Data, transactionId: UInt32) throws -> AnnounceResult {
        let b = [UInt8](data)
        guard b.count >= 8 else { throw TrackerError.malformed }
        let action = BigEndian.u32(b, 0)
        guard BigEndian.u32(b, 4) == transactionId else { throw TrackerError.malformed }
        if action == 3 { throw TrackerError.failure(String(decoding: b[8...], as: UTF8.self)) }
        guard action == 1, b.count >= 20 else { throw TrackerError.malformed }
        let interval = Int(BigEndian.u32(b, 8))
        let leechers = Int(BigEndian.u32(b, 12))
        let seeders = Int(BigEndian.u32(b, 16))
        let peers = PeerAddress.parseCompact(Data(b[20...]))
        return AnnounceResult(interval: max(60, interval), peers: peers, seeders: seeders, leechers: leechers)
    }

    // MARK: UDP scrape (BEP 15, action 2): seeders / completed / leechers for many hashes at once

    /// Most trackers accept up to about 74 hashes in one scrape packet.
    public static let maxScrapeHashes = 70

    public static func udpScrapeRequest(connectionId: UInt64, transactionId: UInt32, infoHashes: [Data]) -> Data {
        var d = Data()
        BigEndian.put64(connectionId, &d)
        BigEndian.put32(2, &d)
        BigEndian.put32(transactionId, &d)
        for h in infoHashes.prefix(maxScrapeHashes) { d.append(h) }
        return d
    }

    /// One entry per hash, in the order they were sent.
    public static func parseUDPScrapeResponse(_ data: Data, transactionId: UInt32, count: Int) throws -> [SwarmCount] {
        let b = [UInt8](data)
        guard b.count >= 8 else { throw TrackerError.malformed }
        let action = BigEndian.u32(b, 0)
        guard BigEndian.u32(b, 4) == transactionId else { throw TrackerError.malformed }
        if action == 3 { throw TrackerError.failure(String(decoding: b[8...], as: UTF8.self)) }
        guard action == 2 else { throw TrackerError.malformed }
        var out: [SwarmCount] = []
        var i = 8
        while out.count < count, i + 12 <= b.count {
            out.append(SwarmCount(seeders: Int(BigEndian.u32(b, i)), leechers: Int(BigEndian.u32(b, i + 8)),
                                  completed: Int(BigEndian.u32(b, i + 4))))
            i += 12
        }
        guard out.count == count else { throw TrackerError.malformed }
        return out
    }
}
