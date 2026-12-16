import Foundation

public enum TorrentInfoError: Error, Equatable {
    case invalid(String)
    case hashMismatch
}

public struct TorrentFile: Equatable, Sendable, Identifiable {
    public let index: Int
    public let path: [String]
    public let length: Int64
    /// Byte offset of the file inside the torrent's concatenated data.
    public let offset: Int64
    public let isPadding: Bool

    public var id: Int { index }
    public var name: String { path.last ?? "file" }
    public var fullPath: String { path.joined(separator: "/") }
    public var byteRange: Range<Int64> { offset..<(offset + length) }
    public var kind: MediaKind { MediaKind(fileName: name) }
}

/// The `info` dictionary of a torrent (BEP 3), plus its SHA-1 info-hash.
public struct TorrentInfo: Sendable, Equatable {
    public let infoHash: Data
    public let name: String
    public let pieceLength: Int
    public let pieceHashes: [Data]
    public let files: [TorrentFile]
    public let totalLength: Int64
    public let isMultiFile: Bool
    /// The bencoded info dictionary exactly as received.
    public let rawInfo: Data

    public var pieceCount: Int { pieceHashes.count }
    public var infoHashHex: String { infoHash.hexString }

    public init(infoDictionary raw: Data, expectedHash: Data? = nil) throws {
        let hash = SHA1Hash.hash(raw)
        if let expected = expectedHash, expected != hash { throw TorrentInfoError.hashMismatch }
        let value = try BDecoder.decode(raw)
        guard let dict = value.dict else { throw TorrentInfoError.invalid("info is not a dictionary") }
        guard let name = (dict["name.utf-8"] ?? dict["name"])?.string, !name.isEmpty else {
            throw TorrentInfoError.invalid("missing name")
        }
        guard let pl = dict["piece length"]?.int, pl > 0, pl <= 64 * 1024 * 1024 else {
            throw TorrentInfoError.invalid("bad piece length")
        }
        guard let pieces = dict["pieces"]?.data, pieces.count % 20 == 0, !pieces.isEmpty else {
            throw TorrentInfoError.invalid("bad pieces")
        }
        var hashes: [Data] = []
        hashes.reserveCapacity(pieces.count / 20)
        let bytes = [UInt8](pieces)
        for i in stride(from: 0, to: bytes.count, by: 20) { hashes.append(Data(bytes[i..<(i + 20)])) }

        var files: [TorrentFile] = []
        var offset: Int64 = 0
        if let list = dict["files"]?.list {
            for (i, entry) in list.enumerated() {
                guard let length = entry["length"]?.int, length >= 0 else { throw TorrentInfoError.invalid("bad file length") }
                let pathList = (entry["path.utf-8"] ?? entry["path"])?.list ?? []
                let path = pathList.compactMap { $0.string }.filter { $0 != ".." && !$0.isEmpty }
                guard !path.isEmpty else { throw TorrentInfoError.invalid("bad file path") }
                let attr = entry["attr"]?.string ?? ""
                let padding = attr.contains("p") || path.last!.hasPrefix(".pad") || path.first == ".pad"
                files.append(TorrentFile(index: i, path: path, length: length, offset: offset, isPadding: padding))
                offset += length
            }
            isMultiFile = true
        } else if let length = dict["length"]?.int, length >= 0 {
            files.append(TorrentFile(index: 0, path: [name], length: length, offset: 0, isPadding: false))
            offset = length
            isMultiFile = false
        } else {
            throw TorrentInfoError.invalid("missing length/files")
        }
        let expectedPieces = Int((offset + pl - 1) / pl)
        guard expectedPieces == hashes.count else { throw TorrentInfoError.invalid("piece count mismatch") }

        self.infoHash = hash
        self.name = name
        self.pieceLength = Int(pl)
        self.pieceHashes = hashes
        self.files = files
        self.totalLength = offset
        self.rawInfo = raw
    }

    /// Parses a complete .torrent file.
    public static func parseTorrentFile(_ data: Data) throws -> (info: TorrentInfo, trackers: [String], webSeeds: [String]) {
        var decoder = BDecoder(data)
        let root = try decoder.decodeRoot()
        guard let span = decoder.topLevelSpans["info"] else { throw TorrentInfoError.invalid("no info dictionary") }
        let info = try TorrentInfo(infoDictionary: data.subdata(in: span))
        var trackers: [String] = []
        if let a = root["announce"]?.string { trackers.append(a) }
        for tier in root["announce-list"]?.list ?? [] {
            for t in tier.list ?? [] { if let s = t.string, !trackers.contains(s) { trackers.append(s) } }
        }
        var seeds: [String] = []
        if let s = root["url-list"]?.string { seeds.append(s) }
        for s in root["url-list"]?.list ?? [] { if let u = s.string { seeds.append(u) } }
        return (info, trackers, seeds)
    }

    public func pieceSize(_ index: Int) -> Int {
        if index == pieceCount - 1 {
            let rem = Int(totalLength - Int64(pieceLength) * Int64(pieceCount - 1))
            return rem
        }
        return pieceLength
    }

    public func pieceOffset(_ index: Int) -> Int64 { Int64(index) * Int64(pieceLength) }

    public func pieceIndex(forOffset offset: Int64) -> Int {
        min(pieceCount - 1, max(0, Int(offset / Int64(pieceLength))))
    }

    /// Pieces that overlap the given file.
    public func pieceRange(forFile index: Int) -> Range<Int> {
        let f = files[index]
        if f.length == 0 { let p = pieceIndex(forOffset: f.offset); return p..<p }
        let first = pieceIndex(forOffset: f.offset)
        let last = pieceIndex(forOffset: f.offset + f.length - 1)
        return first..<(last + 1)
    }

    /// Files a person would want to play, biggest first.
    public var playableFiles: [TorrentFile] {
        files.filter { !$0.isPadding && $0.kind.isPlayable }.sorted { $0.length > $1.length }
    }

    /// The file to stream by default: the largest video, else largest audio, else largest file.
    public var defaultStreamFile: TorrentFile? {
        let real = files.filter { !$0.isPadding }
        if let v = real.filter({ $0.kind == .video }).max(by: { $0.length < $1.length }) { return v }
        if let a = real.filter({ $0.kind == .audio }).max(by: { $0.length < $1.length }) { return a }
        return real.max(by: { $0.length < $1.length })
    }
}
