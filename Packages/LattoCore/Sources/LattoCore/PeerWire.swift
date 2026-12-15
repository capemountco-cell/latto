import Foundation

public struct PeerAddress: Hashable, Sendable, CustomStringConvertible {
    public let host: String
    public let port: UInt16
    public init(host: String, port: UInt16) { self.host = host; self.port = port }
    public var description: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    /// Parses BEP 23 compact IPv4 peers (6 bytes each).
    public static func parseCompact(_ data: Data) -> [PeerAddress] {
        let b = [UInt8](data)
        var out: [PeerAddress] = []
        var i = 0
        while i + 6 <= b.count {
            let port = UInt16(b[i + 4]) << 8 | UInt16(b[i + 5])
            if port != 0 { out.append(PeerAddress(host: "\(b[i]).\(b[i + 1]).\(b[i + 2]).\(b[i + 3])", port: port)) }
            i += 6
        }
        return out
    }

    /// Parses BEP 7 compact IPv6 peers (18 bytes each).
    public static func parseCompact6(_ data: Data) -> [PeerAddress] {
        let b = [UInt8](data)
        var out: [PeerAddress] = []
        var i = 0
        while i + 18 <= b.count {
            var groups: [String] = []
            for g in 0..<8 { groups.append(String(UInt16(b[i + g * 2]) << 8 | UInt16(b[i + g * 2 + 1]), radix: 16)) }
            let port = UInt16(b[i + 16]) << 8 | UInt16(b[i + 17])
            if port != 0 { out.append(PeerAddress(host: groups.joined(separator: ":"), port: port)) }
            i += 18
        }
        return out
    }
}

enum BigEndian {
    static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }
    static func u64(_ b: [UInt8], _ i: Int) -> UInt64 {
        UInt64(u32(b, i)) << 32 | UInt64(u32(b, i + 4))
    }
    static func put32(_ v: UInt32, _ d: inout Data) {
        d.append(contentsOf: [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)])
    }
    static func put64(_ v: UInt64, _ d: inout Data) {
        put32(UInt32(v >> 32), &d); put32(UInt32(v & 0xffff_ffff), &d)
    }
    static func put16(_ v: UInt16, _ d: inout Data) {
        d.append(contentsOf: [UInt8(v >> 8), UInt8(v & 0xff)])
    }
}

public struct Handshake: Equatable {
    public static let protocolName = "BitTorrent protocol"
    public static let length = 68
    public var reserved: [UInt8]
    public var infoHash: Data
    public var peerId: Data

    public init(infoHash: Data, peerId: Data, extensions: Bool = true) {
        var r = [UInt8](repeating: 0, count: 8)
        if extensions { r[5] |= 0x10 } // BEP 10 extension protocol
        self.reserved = r
        self.infoHash = infoHash
        self.peerId = peerId
    }

    public var supportsExtensions: Bool { reserved[5] & 0x10 != 0 }

    public func encoded() -> Data {
        var d = Data([19])
        d.append(contentsOf: Array(Handshake.protocolName.utf8))
        d.append(contentsOf: reserved)
        d.append(infoHash)
        d.append(peerId)
        return d
    }

    public static func parse(_ data: Data) throws -> Handshake {
        let b = [UInt8](data)
        guard b.count >= length, b[0] == 19, Array(b[1..<20]) == Array(protocolName.utf8) else {
            throw PeerWireError.badHandshake
        }
        var h = Handshake(infoHash: Data(b[28..<48]), peerId: Data(b[48..<68]), extensions: false)
        h.reserved = Array(b[20..<28])
        return h
    }
}

public enum PeerWireError: Error, Equatable {
    case badHandshake
    case messageTooLarge(Int)
    case malformed(UInt8)
}

public enum PeerMessage: Equatable {
    case keepAlive
    case choke, unchoke, interested, notInterested
    case have(Int)
    case bitfield(Data)
    case request(index: Int, begin: Int, length: Int)
    case piece(index: Int, begin: Int, block: Data)
    case cancel(index: Int, begin: Int, length: Int)
    case port(UInt16)
    case haveAll, haveNone
    case extended(id: UInt8, payload: Data)
    case unknown(id: UInt8)

    public func encoded() -> Data {
        var body = Data()
        switch self {
        case .keepAlive: return Data([0, 0, 0, 0])
        case .choke: body.append(0)
        case .unchoke: body.append(1)
        case .interested: body.append(2)
        case .notInterested: body.append(3)
        case .have(let i): body.append(4); BigEndian.put32(UInt32(i), &body)
        case .bitfield(let d): body.append(5); body.append(d)
        case .request(let i, let b, let l):
            body.append(6); BigEndian.put32(UInt32(i), &body); BigEndian.put32(UInt32(b), &body); BigEndian.put32(UInt32(l), &body)
        case .piece(let i, let b, let block):
            body.append(7); BigEndian.put32(UInt32(i), &body); BigEndian.put32(UInt32(b), &body); body.append(block)
        case .cancel(let i, let b, let l):
            body.append(8); BigEndian.put32(UInt32(i), &body); BigEndian.put32(UInt32(b), &body); BigEndian.put32(UInt32(l), &body)
        case .port(let p): body.append(9); BigEndian.put16(p, &body)
        case .haveAll: body.append(0x0E)
        case .haveNone: body.append(0x0F)
        case .extended(let id, let payload): body.append(20); body.append(id); body.append(payload)
        case .unknown(let id): body.append(id)
        }
        var out = Data()
        BigEndian.put32(UInt32(body.count), &out)
        out.append(body)
        return out
    }
}

/// Splits a TCP byte stream into length-prefixed peer messages.
public struct MessageFramer {
    public static let maxMessageLength = 4 * 1024 * 1024
    private var buffer: [UInt8] = []
    private var readIndex = 0

    public init() {}

    public mutating func append(_ data: Data) {
        if readIndex > 0 && readIndex > buffer.count / 2 {
            buffer.removeFirst(readIndex)
            readIndex = 0
        }
        buffer.append(contentsOf: data)
    }

    public var bufferedCount: Int { buffer.count - readIndex }

    /// Removes and returns `count` raw bytes (used for the handshake).
    public mutating func take(_ count: Int) -> Data? {
        guard bufferedCount >= count else { return nil }
        let d = Data(buffer[readIndex..<(readIndex + count)])
        readIndex += count
        return d
    }

    public mutating func next() throws -> PeerMessage? {
        guard bufferedCount >= 4 else { return nil }
        let length = Int(BigEndian.u32(buffer, readIndex))
        guard length <= MessageFramer.maxMessageLength else { throw PeerWireError.messageTooLarge(length) }
        guard bufferedCount >= 4 + length else { return nil }
        let start = readIndex + 4
        readIndex = start + length
        if length == 0 { return .keepAlive }
        let id = buffer[start]
        let p = start + 1
        let payloadLength = length - 1
        func need(_ n: Int) throws { if payloadLength < n { throw PeerWireError.malformed(id) } }
        switch id {
        case 0: return .choke
        case 1: return .unchoke
        case 2: return .interested
        case 3: return .notInterested
        case 4: try need(4); return .have(Int(BigEndian.u32(buffer, p)))
        case 5: return .bitfield(Data(buffer[p..<(p + payloadLength)]))
        case 6:
            try need(12)
            return .request(index: Int(BigEndian.u32(buffer, p)), begin: Int(BigEndian.u32(buffer, p + 4)), length: Int(BigEndian.u32(buffer, p + 8)))
        case 7:
            try need(8)
            return .piece(index: Int(BigEndian.u32(buffer, p)), begin: Int(BigEndian.u32(buffer, p + 4)), block: Data(buffer[(p + 8)..<(p + payloadLength)]))
        case 8:
            try need(12)
            return .cancel(index: Int(BigEndian.u32(buffer, p)), begin: Int(BigEndian.u32(buffer, p + 4)), length: Int(BigEndian.u32(buffer, p + 8)))
        case 9: try need(2); return .port(UInt16(buffer[p]) << 8 | UInt16(buffer[p + 1]))
        case 0x0E: return .haveAll
        case 0x0F: return .haveNone
        case 20:
            try need(1)
            return .extended(id: buffer[p], payload: Data(buffer[(p + 1)..<(p + payloadLength)]))
        default: return .unknown(id: id)
        }
    }
}

/// BEP 10 extension handshake and the BEP 9 (ut_metadata) / BEP 11 (ut_pex) messages.
public enum ExtensionProtocol {
    public static let metadataId: UInt8 = 1
    public static let pexId: UInt8 = 2
    public static let metadataPieceSize = 16 * 1024

    public struct HandshakeInfo: Equatable {
        public var messageIds: [String: UInt8] = [:]
        public var metadataSize: Int?
        public var client: String?
        public var requestQueue: Int?
    }

    public static func ourHandshake(metadataSize: Int?) -> Data {
        var d: [String: BValue] = [
            "m": .dict(["ut_metadata": .int(Int64(metadataId)), "ut_pex": .int(Int64(pexId))]),
            "v": .string("Latto 1.0"),
            "reqq": .int(250),
        ]
        if let s = metadataSize { d["metadata_size"] = .int(Int64(s)) }
        return BEncoder.encode(.dict(d))
    }

    public static func parseHandshake(_ payload: Data) -> HandshakeInfo? {
        guard let v = try? BDecoder.decodePrefix(payload).0, let dict = v.dict else { return nil }
        var info = HandshakeInfo()
        for (k, id) in dict["m"]?.dict ?? [:] {
            if let n = id.int, n > 0, n < 256 { info.messageIds[k] = UInt8(n) }
        }
        if let s = dict["metadata_size"]?.int, s > 0 { info.metadataSize = Int(s) }
        info.client = dict["v"]?.string
        if let q = dict["reqq"]?.int, q > 0 { info.requestQueue = Int(q) }
        return info
    }

    public static func metadataRequest(piece: Int) -> Data {
        BEncoder.encode(.dict(["msg_type": .int(0), "piece": .int(Int64(piece))]))
    }

    public enum MetadataMessage: Equatable {
        case request(piece: Int)
        case data(piece: Int, totalSize: Int?, payload: Data)
        case reject(piece: Int)
    }

    public static func parseMetadataMessage(_ payload: Data) -> MetadataMessage? {
        guard let (v, used) = try? BDecoder.decodePrefix(payload), let type = v["msg_type"]?.int, let piece = v["piece"]?.int else { return nil }
        switch type {
        case 0: return .request(piece: Int(piece))
        case 1:
            let total = v["total_size"]?.int.map { Int($0) }
            return .data(piece: Int(piece), totalSize: total, payload: payload.subdata(in: payload.startIndex.advanced(by: used)..<payload.endIndex))
        case 2: return .reject(piece: Int(piece))
        default: return nil
        }
    }

    public static func parsePex(_ payload: Data) -> [PeerAddress] {
        guard let v = try? BDecoder.decodePrefix(payload).0 else { return [] }
        var out: [PeerAddress] = []
        if let a = v["added"]?.data { out += PeerAddress.parseCompact(a) }
        if let a6 = v["added6"]?.data { out += PeerAddress.parseCompact6(a6) }
        return out
    }
}

/// Collects the 16 KiB pieces of the info dictionary fetched over ut_metadata.
public struct MetadataAssembler {
    public let totalSize: Int
    public let infoHash: Data
    private var pieces: [Data?]
    private var requestedAt: [Double]

    public init?(totalSize: Int, infoHash: Data) {
        guard totalSize > 0, totalSize <= 16 * 1024 * 1024 else { return nil }
        self.totalSize = totalSize
        self.infoHash = infoHash
        let n = (totalSize + ExtensionProtocol.metadataPieceSize - 1) / ExtensionProtocol.metadataPieceSize
        pieces = Array(repeating: nil, count: n)
        requestedAt = Array(repeating: 0, count: n)
    }

    public var pieceCount: Int { pieces.count }
    public var receivedCount: Int { pieces.filter { $0 != nil }.count }
    public var progress: Double { Double(receivedCount) / Double(max(1, pieceCount)) }

    /// Pieces to ask for now: never requested, or requested more than `timeout` seconds ago.
    public mutating func piecesToRequest(now: Double, timeout: Double = 8, limit: Int = 4) -> [Int] {
        var out: [Int] = []
        for i in 0..<pieces.count where pieces[i] == nil && now - requestedAt[i] > timeout {
            requestedAt[i] = now
            out.append(i)
            if out.count >= limit { break }
        }
        return out
    }

    public mutating func reset(piece: Int) {
        if piece >= 0 && piece < requestedAt.count { requestedAt[piece] = 0 }
    }

    /// Stores a piece. Returns the full info dictionary once all pieces are in and the hash matches;
    /// on a hash mismatch everything is discarded so it can be fetched again.
    public mutating func receive(piece: Int, data: Data) -> Data? {
        guard piece >= 0 && piece < pieces.count else { return nil }
        let expected = piece == pieces.count - 1
            ? totalSize - piece * ExtensionProtocol.metadataPieceSize
            : ExtensionProtocol.metadataPieceSize
        guard data.count == expected else { return nil }
        pieces[piece] = data
        guard pieces.allSatisfy({ $0 != nil }) else { return nil }
        var full = Data()
        for p in pieces { full.append(p!) }
        if SHA1Hash.hash(full) == infoHash { return full }
        pieces = Array(repeating: nil, count: pieces.count)
        requestedAt = Array(repeating: 0, count: pieces.count)
        return nil
    }
}
