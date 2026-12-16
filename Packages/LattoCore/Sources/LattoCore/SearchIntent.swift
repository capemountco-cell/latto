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
    /// The words before the first year / episode / quality / source marker:
    /// "Josephine" in "Josephine.2026.CAM.1080p", "Josephine Jackson" in
    /// "[OnlyFans] Josephine Jackson Darkstalkers (2026)".
    public var titlePart: String

    static let markerPattern = #"[\(\[]?\b(?:19[2-9]\d|20[0-4]\d)\b|\bs\d{1,2}(?:\s?e\d{1,3})?\b|\b\d{1,2}x\d{2,3}\b|\bseason\b|\bseries\s?\d|\bcomplete\b|\s-\s\d{1,4}\b|\b(?:2160p|1080p|720p|576p|480p|4k|uhd|hdr|web|webrip|web-dl|webdl|bluray|blu-ray|brrip|bdrip|hdrip|dvdrip|dvdscr|hdtv|hdcam|cam|camrip|telesync|hdts|x264|x265|h264|h265|hevc|xvid|proper|repack|remux|imax|extended|unrated|multi|french|german|spanish|italian|hindi)\b"#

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
        var part = cleaned
        if let re = try? NSRegularExpression(pattern: Self.markerPattern, options: [.caseInsensitive]),
           let m = re.firstMatch(in: cleaned, range: NSRange(location: 0, length: (cleaned as NSString).length)), m.range.location > 0 {
            part = (cleaned as NSString).substring(to: m.range.location)
        }
        titlePart = part.trimmingCharacters(in: CharacterSet(charactersIn: " -–:|([")).trimmingCharacters(in: .whitespaces)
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

    /// Adult scene releases: "Studio 24 06 19 Name …", "[OnlyFans] …", "… XXX 1080p".
    /// A plain search for a film title is swamped by these when a performer shares the name.
    public static func isAdult(_ name: String) -> Bool {
        let lower = name.lowercased()
        let words = ["xxx", "onlyfans", "xfans", "porn", "brazzers", "bangbros", "realitykings", "naughtyamerica", "metart",
                     "penthouse", "hentai", "stepmom", "stepsis", "stepsister", "stepdaughter", "milf", "creampie", "blowjob",
                     "big tits", "tits", "anal", "lesbian sex", "[xc]", "galaxxxy", "manyvids", "chaturbate", "camgirl", "fansly"]
        if words.contains(where: { lower.contains($0) }) { return true }
        // Scene naming: a studio name then a yy mm dd date.
        if lower.range(of: #"^[a-z0-9]+(?:\.com)?[ ._-]\d{2}[ ._-]\d{2}[ ._-]\d{2}[ ._-]"#, options: .regularExpression) != nil { return true }
        return false
    }

    /// Books, music, photo sets: never what a film or show search means.
    public static func isNonVideo(_ name: String) -> Bool {
        let lower = name.lowercased()
        let exts = [".epub", ".pdf", ".mobi", ".azw3", ".cbz", ".cbr", ".mp3", ".flac", ".m4a", ".m4b", ".jpg", ".png"]
        if exts.contains(where: { lower.hasSuffix($0) }) { return true }
        return lower.range(of: #"\b(?:epub|audiobook|flac|mp3|photos|imageset|discography|soundtrack|ost)\b"#, options: .regularExpression) != nil
    }

    /// How well a release name matches a title. 1: the release's title words are exactly
    /// the title. 0.55: they start with it ("Josephine Ange Gardien"). 0.35 or less: the title
    /// only turns up somewhere in the name (filtered out).
    public static func titleMatch(_ name: ReleaseName, titles: [String]) -> Double {
        let part = compact(name.titlePart)
        let whole = compact(name.cleaned)
        var variants: [String] = []
        for t in titles where !t.isEmpty {
            variants.append(t)
            if t.lowercased().hasPrefix("the ") { variants.append(String(t.dropFirst(4))) }
        }
        var best = 0.0
        for t in variants {
            let tc = compact(t)
            guard !tc.isEmpty else { continue }
            if part == tc || (part.hasPrefix("the") && part.dropFirst(3) == tc[...]) { return 1 }
            if part.hasPrefix(tc) { best = max(best, 0.55) }
            else if whole.contains(tc) { best = max(best, 0.35) }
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
                            target: (season: Int, episode: Int?)? = nil, knownYear: Int? = nil, hideAdult: Bool = true) -> [Scored] {
        let wantSeason = target?.season ?? intent.season
        let wantEpisode = target?.episode ?? intent.episode
        let isShow = wantSeason != nil || intent.kind == .show
        var scored: [Scored] = []
        for r in results where !isJunk(r.name) && !(hideAdult && isAdult(r.name)) && !isNonVideo(r.name) {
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
                } else {
                    score -= 40   // a film of the same name, not the show
                }
            } else if intent.wantsSeasonPack {
                if name.isSeasonPack { score += 40 }
            } else if intent.kind == .movie && name.season != nil {
                score -= 40
            }

            if let y = intent.year {
                // Typed year: the person means that one.
                if let ny = name.year { score += (abs(y - ny) <= 1 ? 25 : -40) } else { score -= 5 }
            } else if let y = knownYear, !isShow {
                // The lookup's year (the newest film of that name): a nudge, not a filter.
                if let ny = name.year { score += (abs(y - ny) <= 1 ? 15 : -10) }
            }
            if let q = intent.quality {
                score += (r.quality == q ? 25 : -10)
            } else if r.quality == "1080p" {
                score += 6
            } else if r.quality == "4K" {
                score += 3
            }
            let lower = r.name.lowercased()
            if ReleaseInfo.isCam(r.name) { score -= 30 }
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

// MARK: IMDb suggestions (public, no key)

/// IMDb's search-box suggestions: official title, year and whether it's a film or a series.
public struct TitleSuggestion: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case movie, series }
    public var imdbID: String
    public var title: String
    public var year: Int?
    public var kind: Kind
    public var posterURL: String?
    public var cast: String?

    struct Response: Decodable {
        struct Item: Decodable {
            struct Img: Decodable { var imageUrl: String? }
            var id: String?
            var l: String?
            var y: Int?
            var qid: String?
            var s: String?
            var i: Img?
        }
        var d: [Item]?
    }

    public static func url(for query: String) -> URL? {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        guard let first = q.unicodeScalars.first(where: { CharacterSet.alphanumerics.contains($0) }) else { return nil }
        let bucket = CharacterSet.lowercaseLetters.contains(first) && first.isASCII ? String(first) : "x"
        guard let enc = q.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        return URL(string: "https://v2.sg.media-imdb.com/suggestion/\(bucket)/\(enc).json")
    }

    /// Every film or series in the response, in IMDb's order.
    public static func parse(_ data: Data) -> [TitleSuggestion] {
        guard let r = try? JSONDecoder().decode(Response.self, from: data) else { return [] }
        return (r.d ?? []).compactMap { it in
            guard let id = it.id, id.hasPrefix("tt"), let l = it.l else { return nil }
            let kind: Kind
            switch it.qid ?? "" {
            case "movie", "tvMovie", "tvSpecial", "video": kind = .movie
            case "tvSeries", "tvMiniSeries": kind = .series
            default: return nil
            }
            return TitleSuggestion(imdbID: id, title: l, year: it.y, kind: kind, posterURL: it.i?.imageUrl, cast: it.s)
        }
    }

    /// The suggestion that is this exact title. A typed year or kind decides between
    /// same-named titles; otherwise the newest one wins ("Dune" → 2021, "Josephine" → 2026).
    public static func best(_ all: [TitleSuggestion], for intent: SearchIntent) -> TitleSuggestion? {
        func key(_ s: String) -> String {
            var c = SearchRanker.compact(s.folding(options: .diacriticInsensitive, locale: nil))
            if c.hasPrefix("the") && c.count > 5 { c.removeFirst(3) }
            return c
        }
        let want = key(intent.title)
        var pool = all.filter { key($0.title) == want }
        if intent.kind == .show { pool = pool.filter { $0.kind == .series } }
        if intent.kind == .movie { pool = pool.filter { $0.kind == .movie } }
        if let y = intent.year {
            if let exact = pool.first(where: { $0.year.map { abs($0 - y) <= 1 } ?? false }) { return exact }
        }
        return pool.max { ($0.year ?? 0) < ($1.year ?? 0) }
    }
}

/// Turns an intent (and the show, when known) into the queries sent to the indexes.
public enum SearchPlan {
    public static func code(season: Int, episode: Int?) -> String {
        episode.map { String(format: "S%02dE%02d", season, $0) } ?? String(format: "S%02d", season)
    }

    /// Most specific first. Index search is word-based, so both the official spelling
    /// ("VisionQuest") and the typed one ("vision quest") are sent when they differ.
    public static func queries(intent: SearchIntent, officialTitle: String?, target: (season: Int, episode: Int?)?, movieYear: Int? = nil) -> [String] {
        var names: [String] = []
        for n in [officialTitle.map(cleanTitle), intent.title] {
            guard let n, !n.isEmpty, !names.contains(where: { SearchRanker.compact($0) == SearchRanker.compact(n) && $0.lowercased() == n.lowercased() }) else { continue }
            names.append(n)
        }
        var out: [String] = []
        func add(_ q: String) { if !q.isEmpty, !out.contains(where: { $0.lowercased() == q.lowercased() }) { out.append(q) } }
        if let t = target {
            for n in names { add("\(n) \(code(season: t.season, episode: t.episode))") }
        } else if let y = intent.year ?? movieYear {
            // TPB matches "Josephine.2026" but not "Josephine 2026": send both spellings.
            for n in names.prefix(1) {
                add(n.replacingOccurrences(of: " ", with: ".") + ".\(y)")
                add("\(n) \(y)")
            }
        }
        // The bare title as well: catches oddly named releases, and the ranker sorts them.
        for n in names { add(n) }
        return Array(out.prefix(5))
    }

    /// "Grey's Anatomy" → "Greys Anatomy": index search chokes on punctuation.
    static func cleanTitle(_ t: String) -> String {
        t.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
            .replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

// MARK: Covers

public enum CoverLookup {
    /// What to look up on IMDb for a torrent's name: "Josephine.2026.CAM.1080p" → film
    /// "josephine" (2026); "VisionQuest.S01E08.1080p" → series "visionquest".
    /// nil when no title is left to look up.
    public static func intent(forRelease name: String) -> SearchIntent? {
        let r = ReleaseName(name)
        let title = r.titlePart.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard title.count >= 2,
              title.range(of: "^(?:" + ReleaseName.markerPattern + ")", options: [.regularExpression, .caseInsensitive]) == nil
        else { return nil }
        var i = SearchIntent(title: title.lowercased())
        i.year = r.year
        if r.season != nil || r.episode != nil || r.isSeasonPack { i.kind = .show }
        return i
    }

    /// The kazaa poster endpoint for an IMDb id (it tries MoviePosterDB, then IMDb).
    public static func endpoint(base: URL, imdbID: String, width: Int = 300) -> URL? {
        guard imdbID.range(of: #"^tt\d{5,10}$"#, options: .regularExpression) != nil else { return nil }
        var c = URLComponents(url: base.appendingPathComponent("functions/v1/latto-posters"), resolvingAgainstBaseURL: false)
        c?.queryItems = [URLQueryItem(name: "imdb", value: imdbID), URLQueryItem(name: "width", value: String(width))]
        return c?.url
    }
}

extension ReleaseName {
    /// A short, readable name for a torrent file: "VisionQuest · S01E07",
    /// "Josephine (2026)", "The Bear · Season 2". Falls back to the cleaned name
    /// without its extension when no title can be picked out.
    public static func displayTitle(_ raw: String) -> String {
        let noExt = raw.replacingOccurrences(of: #"\.(mkv|mp4|m4v|avi|mov|webm|ts|wmv|flv)$"#, with: "", options: [.regularExpression, .caseInsensitive])
        let r = ReleaseName(noExt)
        let title = r.titlePart.trimmingCharacters(in: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: ")!?'")))
        let startsWithMarker = title.range(of: "^(?:" + markerPattern + ")", options: [.regularExpression, .caseInsensitive]) != nil
        guard title.count >= 2, !startsWithMarker else { return r.cleaned }
        if let s = r.season, let e = r.episode { return "\(title) · " + String(format: "S%02dE%02d", s, e) }
        if let s = r.season { return "\(title) · Season \(s)" }
        if let y = r.year { return "\(title) (\(y))" }
        return title
    }
}
