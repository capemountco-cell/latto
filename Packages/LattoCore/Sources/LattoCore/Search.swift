import Foundation

public struct SearchResult: Codable, Hashable, Identifiable, Sendable {
    public var infoHash: String?
    public var name: String
    public var sizeBytes: Int64
    public var seeders: Int
    public var leechers: Int
    public var source: String
    public var addedUnix: Int64?
    public var magnet: String?
    /// For sources whose result lists link to a details page instead of a magnet.
    public var detailURL: String?

    public init(infoHash: String?, name: String, sizeBytes: Int64, seeders: Int, leechers: Int, source: String,
                addedUnix: Int64? = nil, magnet: String?, detailURL: String? = nil) {
        self.infoHash = infoHash?.lowercased()
        self.name = name
        self.sizeBytes = sizeBytes
        self.seeders = seeders
        self.leechers = leechers
        self.source = source
        self.addedUnix = addedUnix
        self.magnet = magnet
        self.detailURL = detailURL
    }

    public var id: String { infoHash ?? detailURL ?? name }
    public var quality: String? { ReleaseInfo.quality(in: name) }
}

public struct SearchResponse: Codable, Sendable {
    public var query: String
    public var cached: Bool?
    public var results: [SearchResult]
    public var errors: [String]?
}

public enum SearchMerge {
    /// De-duplicates by info-hash (keeping the best-seeded copy and noting every source)
    /// and sorts by seeders.
    public static func merge(_ lists: [[SearchResult]]) -> [SearchResult] {
        var byKey: [String: SearchResult] = [:]
        var order: [String] = []
        for list in lists {
            for r in list {
                let key = r.infoHash ?? r.detailURL ?? r.name
                if var existing = byKey[key] {
                    let sources = Set(existing.source.components(separatedBy: ", ")).union(r.source.components(separatedBy: ", "))
                    if r.seeders > existing.seeders {
                        var replacement = r
                        replacement.magnet = r.magnet ?? existing.magnet
                        existing = replacement
                    } else if existing.magnet == nil {
                        existing.magnet = r.magnet
                    }
                    existing.source = sources.sorted().joined(separator: ", ")
                    byKey[key] = existing
                } else {
                    byKey[key] = r
                    order.append(key)
                }
            }
        }
        return order.compactMap { byKey[$0] }.sorted { $0.seeders > $1.seeders }
    }
}

public enum MagnetExtractor {
    /// Finds every magnet link in a blob of HTML or text.
    public static func magnets(in html: String) -> [String] {
        let pattern = "magnet:\\?xt=urn:btih:[^\"'<>\\s]+"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = html as NSString
        var out: [String] = []
        for m in re.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let s = ns.substring(with: m.range).replacingOccurrences(of: "&amp;", with: "&")
            if !out.contains(s) { out.append(s) }
        }
        return out
    }
}

public enum SizeParser {
    /// "1.4 GB" / "700 MiB" → bytes.
    public static func bytes(_ text: String) -> Int64 {
        let pattern = "([0-9]+(?:[.,][0-9]+)?)\\s*(TIB|GIB|MIB|KIB|TB|GB|MB|KB|B)\\b"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) else { return 0 }
        let ns = text as NSString
        let number = Double(ns.substring(with: m.range(at: 1)).replacingOccurrences(of: ",", with: ".")) ?? 0
        let unit = ns.substring(with: m.range(at: 2)).uppercased()
        let mult: Double
        switch unit {
        case "TB": mult = 1e12
        case "TIB": mult = pow(1024, 4)
        case "GB": mult = 1e9
        case "GIB": mult = pow(1024, 3)
        case "MB": mult = 1e6
        case "MIB": mult = pow(1024, 2)
        case "KB": mult = 1e3
        case "KIB": mult = 1024
        default: mult = 1
        }
        return Int64(number * mult)
    }
}

/// A row scraped from an index page by the in-app web view (see ExtToScraper in the app).
public struct ScrapedRow: Codable, Equatable, Sendable {
    public var title: String
    public var href: String?
    public var magnet: String?
    public var cells: [String]

    public init(title: String, href: String?, magnet: String?, cells: [String]) {
        self.title = title; self.href = href; self.magnet = magnet; self.cells = cells
    }

    /// Converts to a search result: size is the first cell that looks like a size; seeders and
    /// leechers are the first two plain integers that follow it.
    public func toResult(source: String) -> SearchResult? {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count >= 3 else { return nil }
        var size: Int64 = 0
        var sizeIndex = -1
        for (i, c) in cells.enumerated() {
            let b = SizeParser.bytes(c)
            if b > 0 { size = b; sizeIndex = i; break }
        }
        var numbers: [Int] = []
        for c in cells.dropFirst(sizeIndex + 1) {
            let t = c.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "")
            if let n = Int(t) { numbers.append(n) }
        }
        var hash: String?
        if let m = magnet, let link = try? MagnetLink(string: m) { hash = link.infoHashHex }
        guard magnet != nil || href != nil else { return nil }
        return SearchResult(infoHash: hash, name: name, sizeBytes: size,
                            seeders: numbers.first ?? 0, leechers: numbers.dropFirst().first ?? 0,
                            source: source, magnet: magnet, detailURL: href)
    }
}
