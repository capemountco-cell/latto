import Foundation

/// What a typed search actually asks for. "vision quest latest episode",
/// "give me the newest episode of the bear in 4k", "severance s2e3",
/// "dune part two 2024 movie" all reduce to a clean title plus what to pick.
public struct SearchIntent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case any, show, movie }

    /// The title with the request words taken out, e.g. "vision quest".
    public var title: String
    public var kind: Kind = .any
    /// "latest", "newest", "new", "last", "most recent" episode.
    public var wantsLatest = false
    public var season: Int?
    public var episode: Int?
    /// "season 2" or "complete" with no episode: a season pack is the answer.
    public var wantsSeasonPack = false
    public var year: Int?
    /// "4K", "1080p" or "720p", as ReleaseInfo.quality reports it.
    public var quality: String?

    public var isEpisodeQuery: Bool { wantsLatest || episode != nil }

    public init(title: String) { self.title = title }

    public static func parse(_ raw: String) -> SearchIntent {
        var s = " " + raw.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "[,!?;:\"]", with: " ", options: .regularExpression) + " "
        var intent = SearchIntent(title: "")

        func take(_ pattern: String, _ apply: ([String]) -> Void) {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return }
            while true {
                let ns = s as NSString
                guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return }
                var groups: [String] = []
                for i in 0..<m.numberOfRanges {
                    let r = m.range(at: i)
                    groups.append(r.location == NSNotFound ? "" : ns.substring(with: r))
                }
                apply(groups)
                s = ns.replacingCharacters(in: m.range, with: " ")
            }
        }

        // Episode codes first, so "s01e08" isn't read as a year or a title word.
        take(#"\bs(\d{1,2})\s*e(\d{1,3})\b"#) { g in intent.season = Int(g[1]); intent.episode = Int(g[2]) }
        take(#"\b(\d{1,2})x(\d{2,3})\b"#) { g in intent.season = Int(g[1]); intent.episode = Int(g[2]) }
        take(#"\bseason\s+(\d{1,2})\s*(?:,\s*)?(?:episode|ep\.?|e)\s*(\d{1,3})\b"#) { g in intent.season = Int(g[1]); intent.episode = Int(g[2]) }
        take(#"\b(?:episode|ep\.?)\s*(\d{1,3})\s+(?:of\s+)?(?:season|s)\s*(\d{1,2})\b"#) { g in intent.episode = Int(g[1]); intent.season = Int(g[2]) }
        take(#"\b(?:episode|ep\.?)\s*(\d{1,3})\b"#) { g in intent.episode = Int(g[1]) }
        take(#"\b(?:season|series)\s*(\d{1,2})\b|\bs(\d{1,2})\b"#) { g in intent.season = Int(g[1].isEmpty ? g[2] : g[1]) }

        // "latest episode", "the newest ep of", "most recent episodes"
        let fresh = #"(?:latest|newest|new|last|most\s+recent|recent|current|next)"#
        take(#"\b(?:the\s+)?\#(fresh)\s+(?:episodes?|eps?|ep)\b(?:\s+of)?"#) { _ in intent.wantsLatest = true }
        take(#"\b(?:the\s+)?\#(fresh)\s+(?:season)\b(?:\s+of)?"#) { _ in intent.wantsSeasonPack = true; intent.kind = .show }
        take(#"\b(?:full|complete|whole|entire|all)\s+(?:season|series|episodes)\b(?:\s+of)?"#) { _ in intent.wantsSeasonPack = true }
        take(#"\bcomplete\b"#) { _ in intent.wantsSeasonPack = true }

        // Quality.
        take(#"\b(?:in\s+)?(?:4k|uhd|2160p?)\b"#) { _ in intent.quality = "4K" }
        take(#"\b(?:in\s+)?(?:1080p?|full\s*hd|fhd)\b"#) { _ in intent.quality = "1080p" }
        take(#"\b(?:in\s+)?720p?\b"#) { _ in intent.quality = "720p" }

        // What kind of thing.
        // Only clear-cut forms, so "The Truman Show" and "Scary Movie" keep their last word.
        take(#"\b(?:the\s+)?tv\s+(?:show|series)\b|\btv\b|\bthe\s+(?:show|series)\s*$"#) { _ in intent.kind = .show }
        take(#"^\s*the\s+(?:movie|film)\b|\bthe\s+(?:movie|film)\s*$"#) { _ in intent.kind = .movie }

        // A release year, kept only when something else is left as the title.
        // Not a "year" past next year: "Blade Runner 2049" keeps its number.
        let maxYear = Calendar(identifier: .gregorian).component(.year, from: Date()) + 1
        take(#"\b(19[2-9]\d|20[0-4]\d)\s+(?:movie|film)\s*$"#) { g in
            if let y = Int(g[1]), y <= maxYear { intent.year = y; intent.kind = .movie }
        }
        if intent.year == nil,
           let re = try? NSRegularExpression(pattern: #"\b(19[2-9]\d|20[0-4]\d)\s*$"#),
           let m = re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)),
           let y = Int((s as NSString).substring(with: m.range(at: 1))), y <= maxYear {
            intent.year = y
            s = (s as NSString).replacingCharacters(in: m.range, with: " ")
        }

        // Request words around the title.
        let filler = ["can you", "could you", "please", "i want to watch", "i want to see", "i want", "i'd like", "id like",
                      "give me", "get me", "show me", "find me", "find", "search for", "search", "look for", "looking for",
                      "play", "stream", "watch", "download", "torrent", "magnet", "for me", "the latest", "latest", "newest", "episodes", "episode"]
        for f in filler.sorted(by: { $0.count > $1.count }) {
            take(#"(?:^|\s)"# + NSRegularExpression.escapedPattern(for: f) + #"(?=\s)"#) { _ in }
        }

        var title = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        // A leading/trailing lone article or "and" left behind by the cuts.
        for edge in ["the", "a", "an", "and", "of", "in", "for", "from"] {
            if title.hasSuffix(" " + edge) { title = String(title.dropLast(edge.count + 1)) }
        }
        for lead in ["of ", "for ", "from ", "and ", "in "] where title.hasPrefix(lead) {
            title = String(title.dropFirst(lead.count))
        }
        if title.isEmpty, let y = intent.year {
            // "1917" is a title, not a year.
            title = String(y)
            intent.year = nil
        }
        intent.title = title
        if intent.isEpisodeQuery || intent.wantsSeasonPack { if intent.kind == .any { intent.kind = .show } }
        return intent
    }
}

/// Parsed bits of a release name.
public struct ReleaseName: Equatable, Sendable {
    public var cleaned: String
    public var season: Int?
    public var episode: Int?
    /// "S01", "Season 1", "S01 Complete" with no single episode.
    public var isSeasonPack: Bool
    public var year: Int?

    public init(_ raw: String) {
        var n = raw
        // Site watermarks: "www.UIndex.org    -    Show S01E01", "[EZTVx.to]", "【www.site.com】"
        n = n.replacingOccurrences(of: #"^\s*(?:\[[^\]]*\]|【[^】]*】|\(?www\.[^\s\)]+\)?)\s*[-–|:]*\s*"#, with: "", options: .regularExpression)
        n = n.replacingOccurrences(of: #"\[(?:[a-z0-9]+\.)+(?:to|org|com|net|cc|me)\]"#, with: " ", options: [.regularExpression, .caseInsensitive])
        n = n.replacingOccurrences(of: #"[._]"#, with: " ", options: .regularExpression)
        cleaned = n.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        let lower = cleaned.lowercased()

        func first(_ pattern: String) -> [String]? {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
            let ns = lower as NSString
            guard let m = re.firstMatch(in: lower, range: NSRange(location: 0, length: ns.length)) else { return nil }
            return (0..<m.numberOfRanges).map { m.range(at: $0).location == NSNotFound ? "" : ns.substring(with: m.range(at: $0)) }
        }
        if let g = first(#"\bs(\d{1,2})\s?e(\d{1,3})\b"#) ?? first(#"\b(\d{1,2})x(\d{2,3})\b"#) {
            season = Int(g[1]); episode = Int(g[2]); isSeasonPack = false
        } else if let g = first(#"\b(?:s(\d{1,2})(?!\d)|season\s?(\d{1,2}))\b"#) {
            season = Int(g[1].isEmpty ? g[2] : g[1]); episode = nil; isSeasonPack = true
        } else {
            season = nil; episode = nil
            isSeasonPack = lower.contains("complete series") || lower.contains("complete season")
        }
        if let g = first(#"\b(19[2-9]\d|20[0-4]\d)\b"#) { year = Int(g[1]) }
    }
}

/// Puts the results that answer the question first, and hides the ones that don't.
public enum SearchRanker {
    /// Lowercased letters and digits only, so "VisionQuest" matches "Vision Quest" and "vision.quest".
    public static func compact(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// Never streamable, and in torrent search often malware bait ("Show S01E08 1080p.exe").
    public static func isJunk(_ name: String) -> Bool {
        let lower = name.lowercased().trimmingCharacters(in: .whitespaces)
        let bad = [".exe", ".scr", ".bat", ".cmd", ".msi", ".lnk", ".apk", ".dmg", ".pkg", ".zip", ".rar", ".7z", ".iso", ".js", ".vbs"]
        if bad.contains(where: { lower.hasSuffix($0) }) { return true }
        if lower.contains("password") || lower.contains("keygen") || lower.contains("crack") { return true }
        return false
    }

    /// How well a release name matches a title: 1 for a full match before the episode
    /// or year marker, a fraction for partial word overlap, 0 for none.
    public static func titleMatch(_ name: ReleaseName, titles: [String]) -> Double {
        let nameCompact = compact(name.cleaned)
        let lowerName = name.cleaned.lowercased()
        var best = 0.0
        let stop: Set<String> = ["the", "a", "an", "of", "and", "&"]
        var variants: [String] = []
        for t in titles where !t.isEmpty {
            variants.append(t)
            let lower = t.lowercased()
            if lower.hasPrefix("the ") { variants.append(String(t.dropFirst(4))) }
        }
        for t in variants {
            let tc = compact(t)
            guard !tc.isEmpty else { continue }
            if let r = nameCompact.range(of: tc) {
                // Title near the start of the name counts most ("VisionQuest S01E08…" over "…VisionQuest Reaction").
                let offset = nameCompact.distance(from: nameCompact.startIndex, to: r.lowerBound)
                best = max(best, offset <= 2 ? 1 : 0.85)
            } else {
                let words = t.lowercased().split(separator: " ").map(String.init).filter { !stop.contains($0) && ($0.count > 1 || Int($0) != nil) }
                guard !words.isEmpty else { continue }
                let hits = words.filter { lowerName.contains($0) }.count
                best = max(best, 0.6 * Double(hits) / Double(words.count))
            }
        }
        return best
    }

    public struct Scored: Sendable {
        public var result: SearchResult
        public var score: Double
        public var exact: Bool
    }

    /// Scores and sorts. `titles` are the spellings to accept (the parsed title and,
    /// when known, the official one). `target` is the season/episode being asked for.
    public static func rank(_ results: [SearchResult], intent: SearchIntent, titles: [String],
                            target: (season: Int, episode: Int?)? = nil) -> [Scored] {
        let wantSeason = target?.season ?? intent.season
        let wantEpisode = target?.episode ?? intent.episode
        var scored: [Scored] = []
        for r in results where !isJunk(r.name) {
            let name = ReleaseName(r.name)
            let match = titleMatch(name, titles: titles)
            guard match >= 0.5 else { continue }
            var score = match * 100
            var exact = false

            if let ws = wantSeason {
                if name.season == ws {
                    if let we = wantEpisode {
                        if name.episode == we { score += 80; exact = true }
                        else if name.isSeasonPack { score += 25 }   // holds the episode, but a bigger download
                        else { score -= 40 }
                    } else {
                        if name.isSeasonPack { score += 60; exact = true } else { score += 15 }
                    }
                } else if name.season != nil {
                    score -= 50
                }
            } else if intent.wantsSeasonPack {
                if name.isSeasonPack { score += 40 }
            } else if intent.kind == .movie && name.season != nil {
                score -= 40
            }

            if let y = intent.year, let ny = name.year { score += (y == ny ? 20 : -30) }
            if let q = intent.quality {
                score += (r.quality == q ? 25 : -10)
            } else if r.quality == "1080p" {
                score += 6
            } else if r.quality == "4K" {
                score += 3
            }
            let lower = r.name.lowercased()
            if lower.range(of: #"\b(?:hd)?cam(?:rip)?\b|\bhdts\b|\btelesync\b|\b(?:ts|tc)\b(?=.*(?:x264|xvid|h264))"#, options: .regularExpression) != nil { score -= 30 }
            if lower.contains("sample") || lower.contains("trailer") { score -= 40 }
            // Seeders decide among equally good matches; a dead torrent can't stream.
            score += min(30, log2(Double(r.seeders) + 1) * 3)
            if r.seeders == 0 { score -= 25 }
            scored.append(Scored(result: r, score: score, exact: exact))
        }
        return scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.result.seeders > $1.result.seeders }
    }
}

// MARK: TVMaze (public, no key)

/// Just the parts of a TVMaze show used to work out "the latest episode".
public struct TVShowInfo: Decodable, Equatable, Sendable {
    public struct Episode: Decodable, Equatable, Sendable {
        public var name: String?
        public var season: Int
        public var number: Int?
        public var airdate: String?
    }
    public struct Image: Decodable, Equatable, Sendable { public var medium: String?; public var original: String? }
    struct Embedded: Decodable, Equatable, Sendable {
        var previousepisode: Episode?
        var nextepisode: Episode?
    }

    public var id: Int
    public var name: String
    public var premiered: String?
    public var status: String?
    public var image: Image?
    var _embedded: Embedded?

    public var latestAired: Episode? { _embedded?.previousepisode }
    public var upcoming: Episode? { _embedded?.nextepisode }

    public static func searchURL(_ title: String) -> URL {
        var c = URLComponents(string: "https://api.tvmaze.com/singlesearch/shows")!
        c.queryItems = [URLQueryItem(name: "q", value: title),
                        URLQueryItem(name: "embed[]", value: "previousepisode"),
                        URLQueryItem(name: "embed[]", value: "nextepisode")]
        return c.url!
    }
}

/// Turns an intent (and the show, when known) into the queries sent to the indexes.
public enum SearchPlan {
    public static func code(season: Int, episode: Int?) -> String {
        episode.map { String(format: "S%02dE%02d", season, $0) } ?? String(format: "S%02d", season)
    }

    /// Most specific first. Index search is word-based, so both the official spelling
    /// ("VisionQuest") and the typed one ("vision quest") are sent when they differ.
    public static func queries(intent: SearchIntent, officialTitle: String?, target: (season: Int, episode: Int?)?) -> [String] {
        var names: [String] = []
        for n in [officialTitle.map(cleanTitle), intent.title] {
            guard let n, !n.isEmpty, !names.contains(where: { SearchRanker.compact($0) == SearchRanker.compact(n) && $0.lowercased() == n.lowercased() }) else { continue }
            names.append(n)
        }
        var out: [String] = []
        func add(_ q: String) { if !q.isEmpty, !out.contains(where: { $0.lowercased() == q.lowercased() }) { out.append(q) } }
        if let t = target {
            for n in names { add("\(n) \(code(season: t.season, episode: t.episode))") }
        } else if intent.kind == .movie, let y = intent.year {
            for n in names { add("\(n) \(y)") }
        }
        // The bare title as well: catches oddly named releases, and the ranker sorts them.
        for n in names { add(n) }
        return Array(out.prefix(4))
    }

    /// "Grey's Anatomy" → "Greys Anatomy": index search chokes on punctuation.
    static func cleanTitle(_ t: String) -> String {
        t.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}
