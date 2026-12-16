import Foundation

public enum MagnetError: Error, Equatable {
    case notAMagnet
    case missingInfoHash
    case invalidInfoHash
}

/// A parsed `magnet:` URI (BEP 9) with the extensions WebTorrent uses:
/// `ws` (web seeds, BEP 19) and `xs` (exact source: a URL to the .torrent file).
public struct MagnetLink: Equatable, Hashable, Sendable {
    public var infoHash: Data
    public var displayName: String?
    public var trackers: [String]
    public var webSeeds: [String]
    public var exactSources: [String]
    public var exactLength: Int64?

    public init(infoHash: Data, displayName: String? = nil, trackers: [String] = [], webSeeds: [String] = [], exactSources: [String] = [], exactLength: Int64? = nil) {
        self.infoHash = infoHash
        self.displayName = displayName
        self.trackers = trackers
        self.webSeeds = webSeeds
        self.exactSources = exactSources
        self.exactLength = exactLength
    }

    public var infoHashHex: String { infoHash.hexString }

    public init(string raw: String) throws {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.lowercased().hasPrefix("magnet:?") else { throw MagnetError.notAMagnet }
        let query = s.dropFirst("magnet:?".count)
        var hash: Data?
        var name: String?
        var trackers: [String] = []
        var seeds: [String] = []
        var sources: [String] = []
        var length: Int64?
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            var key = String(parts[0]).lowercased()
            if let dot = key.firstIndex(of: ".") { key = String(key[..<dot]) } // tr.1 → tr
            let value = MagnetLink.percentDecode(String(parts[1]))
            switch key {
            case "xt":
                let lower = value.lowercased()
                if lower.hasPrefix("urn:btih:") {
                    let h = String(value.dropFirst("urn:btih:".count))
                    guard let decoded = MagnetLink.decodeInfoHash(h) else { throw MagnetError.invalidInfoHash }
                    hash = decoded
                }
            case "dn": name = value
            case "tr": if !trackers.contains(value) { trackers.append(value) }
            case "ws": if !seeds.contains(value) { seeds.append(value) }
            case "xs", "as": if value.hasPrefix("http") { sources.append(value) }
            case "xl": length = Int64(value)
            default: break
            }
        }
        guard let infoHash = hash else { throw MagnetError.missingInfoHash }
        self.init(infoHash: infoHash, displayName: name, trackers: trackers, webSeeds: seeds, exactSources: sources, exactLength: length)
    }

    /// Accepts a magnet URI, a 40-character hex info-hash or a 32-character base32 info-hash.
    public static func parse(userInput: String) -> MagnetLink? {
        let s = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if let m = try? MagnetLink(string: s) { return m }
        if let h = decodeInfoHash(s) { return MagnetLink(infoHash: h) }
        return nil
    }

    public static func decodeInfoHash(_ s: String) -> Data? {
        if s.count == 40, let d = Data(hexString: s) { return d }
        if s.count == 32 { return base32Decode(s.uppercased()) }
        return nil
    }

    public var uriString: String {
        var s = "magnet:?xt=urn:btih:\(infoHashHex)"
        if let n = displayName { s += "&dn=" + MagnetLink.percentEncode(n) }
        if let l = exactLength { s += "&xl=\(l)" }
        for t in trackers { s += "&tr=" + MagnetLink.percentEncode(t) }
        for w in webSeeds { s += "&ws=" + MagnetLink.percentEncode(w) }
        for x in exactSources { s += "&xs=" + MagnetLink.percentEncode(x) }
        return s
    }

    static func percentDecode(_ s: String) -> String {
        let plusFixed = s.replacingOccurrences(of: "+", with: " ")
        return plusFixed.removingPercentEncoding ?? plusFixed
    }

    static func percentEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    static func base32Decode(_ s: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var lookup: [Character: UInt8] = [:]
        for (i, c) in alphabet.enumerated() { lookup[c] = UInt8(i) }
        var bits: UInt32 = 0
        var bitCount = 0
        var out = [UInt8]()
        for c in s {
            guard let v = lookup[c] else { return nil }
            bits = (bits << 5) | UInt32(v)
            bitCount += 5
            if bitCount >= 8 {
                bitCount -= 8
                out.append(UInt8((bits >> UInt32(bitCount)) & 0xff))
            }
        }
        return out.count == 20 ? Data(out) : nil
    }

    /// Well-known public trackers added to every swarm so magnets without
    /// trackers (or with dead ones) still find peers.
    public static let defaultTrackers: [String] = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://exodus.desync.com:6969/announce",
        "udp://explodie.org:6969/announce",
        "udp://tracker.openbittorrent.com:6969/announce",
        "udp://open.demonii.com:1337/announce",
        "udp://tracker.tiny-vps.com:6969/announce",
        "https://tracker.opentrackr.org:443/announce",
        "http://tracker.opentrackr.org:1337/announce",
    ]
}
