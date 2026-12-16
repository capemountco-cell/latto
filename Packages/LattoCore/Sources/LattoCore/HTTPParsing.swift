import Foundation

public struct HTTPRequestHead: Equatable {
    public let method: String
    public let path: String
    public let headers: [String: String]

    /// Parses a request head (everything up to the blank line).
    public static func parse(_ data: Data) -> HTTPRequestHead? {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return nil }
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return nil }
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }
        return HTTPRequestHead(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers)
    }

    /// Index just past the CRLFCRLF that ends the head, if present.
    public static func headEnd(in data: Data) -> Int? {
        let b = [UInt8](data)
        guard b.count >= 4 else { return nil }
        for i in 0...(b.count - 4) where b[i] == 13 && b[i + 1] == 10 && b[i + 2] == 13 && b[i + 3] == 10 {
            return i + 4
        }
        return nil
    }
}

public enum ByteRangeParser {
    /// Parses a single `Range: bytes=…` header against a resource of `length` bytes.
    /// Returns nil for a missing/unsatisfiable range (caller serves 416 or the whole body).
    public static func parse(_ header: String?, length: Int64) -> ClosedRange<Int64>? {
        guard let header, length > 0 else { return nil }
        let h = header.trimmingCharacters(in: .whitespaces).lowercased()
        guard h.hasPrefix("bytes=") else { return nil }
        let spec = h.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let suffix = Int64(parts[1]), suffix > 0 else { return nil }
            return max(0, length - suffix)...(length - 1)
        }
        guard let start = Int64(parts[0]), start < length else { return nil }
        if parts[1].isEmpty { return start...(length - 1) }
        guard let end = Int64(parts[1]), end >= start else { return nil }
        return start...min(end, length - 1)
    }
}

public enum WebSeedMapper {
    public struct Segment: Equatable {
        public let fileIndex: Int
        public let fileOffset: Int64
        public let length: Int
    }

    /// The file byte ranges that make up one piece.
    public static func segments(info: TorrentInfo, piece: Int) -> [Segment] {
        let start = info.pieceOffset(piece)
        let end = start + Int64(info.pieceSize(piece))
        var out: [Segment] = []
        for f in info.files where f.length > 0 {
            let s = max(start, f.offset)
            let e = min(end, f.offset + f.length)
            if s < e { out.append(Segment(fileIndex: f.index, fileOffset: s - f.offset, length: Int(e - s))) }
        }
        return out
    }

    /// BEP 19 URL of a file for a web seed base URL.
    public static func url(base: String, info: TorrentInfo, file: TorrentFile) -> URL? {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#;")
        func enc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s }
        if !info.isMultiFile {
            return URL(string: base.hasSuffix("/") ? base + enc(info.name) : base)
        }
        var b = base
        if !b.hasSuffix("/") { b += "/" }
        return URL(string: b + enc(info.name) + "/" + file.path.map(enc).joined(separator: "/"))
    }
}
