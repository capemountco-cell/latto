import Foundation
import LattoCore

struct FeaturedItem: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String
    let magnet: String
    let posterURL: String?
    let sizeBytes: Int64?

    enum CodingKeys: String, CodingKey {
        case id, title, subtitle, magnet
        case posterURL = "poster_url"
        case sizeBytes = "size_bytes"
    }
}

enum FeaturedService {
    private static var cacheURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("latto-featured.json")
    }

    static func cached() -> [FeaturedItem] {
        guard let d = try? Data(contentsOf: cacheURL) else { return [] }
        return (try? JSONDecoder().decode([FeaturedItem].self, from: d)) ?? []
    }

    static func fetch() async throws -> [FeaturedItem] {
        var c = URLComponents(url: Config.supabaseURL.appendingPathComponent("rest/v1/latto_featured"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "select", value: "id,title,subtitle,magnet,poster_url,size_bytes"),
                        URLQueryItem(name: "order", value: "sort.asc")]
        var req = URLRequest(url: c.url!, timeoutInterval: 12)
        req.setValue(Config.supabasePublishableKey, forHTTPHeaderField: "apikey")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let items = try JSONDecoder().decode([FeaturedItem].self, from: data)
        try? data.write(to: cacheURL, options: .atomic)
        return items
    }
}

struct SearchOutcome {
    var results: [SearchResult]
    var errors: [String]
    /// What the query was understood as ("Latest episode of VisionQuest: S01E08 Forever").
    var answer: SearchAnswer? = nil
    /// Results that are exactly what was asked for (the right episode, the season pack).
    var exactIDs: Set<String> = []
}

struct SearchAnswer: Equatable {
    var heading: String
    var title: String
    var detail: String
    var posterURL: String?
}

/// Searches every enabled source at once: the Supabase aggregator (Torrents-CSV, TPB, Nyaa)
/// and ext.to, which is scraped on-device because it blocks servers.
@MainActor
final class SearchService {
    private let defaults = UserDefaults.standard

    func isEnabled(_ s: SourceID) -> Bool { defaults.object(forKey: s.settingsKey) as? Bool ?? true }

    /// Understands the request ("vision quest latest episode"), looks the show up on TVMaze
    /// for its official name and latest aired episode, asks every source with the right
    /// words, then ranks by how well each result answers the question.
    func search(_ query: String) async -> SearchOutcome {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return SearchOutcome(results: [], errors: ["Type at least two characters."]) }
        let intent = SearchIntent.parse(q)
        let title = intent.title.isEmpty ? q : intent.title

        // IMDb says what the title is (film or series, which year); TVMaze has episode lists.
        async let suggestionsTask = Self.lookUpTitles(title)
        async let showTask: TVShowInfo? = intent.kind == .movie ? nil : Self.lookUpShow(title)
        let suggestion = TitleSuggestion.best(await suggestionsTask, for: intent)
        var show = await showTask
        if show == nil, let s = suggestion, s.kind == .series, SearchRanker.compact(s.title) != SearchRanker.compact(title) {
            show = await Self.lookUpShow(s.title)
        }
        // A same-named film is the better answer unless the request is about episodes.
        if let s = suggestion, s.kind == .movie, !intent.isEpisodeQuery, intent.season == nil, intent.kind != .show {
            show = nil
        }
        let movie = suggestion?.kind == .movie && show == nil ? suggestion : nil
        var target: (season: Int, episode: Int?)?
        var answer: SearchAnswer?
        if let show {
            if intent.wantsLatest, let ep = show.latestAired, let n = ep.number {
                target = (ep.season, n)
                answer = SearchAnswer(heading: "Latest episode", title: "\(show.name) · \(SearchPlan.code(season: ep.season, episode: n))",
                                      detail: Self.episodeLine(ep, upcoming: show.upcoming), posterURL: show.image?.medium)
            } else if let e = intent.episode {
                let season = intent.season ?? show.latestAired?.season ?? 1
                target = (season, e)
                answer = SearchAnswer(heading: "Episode", title: "\(show.name) · \(SearchPlan.code(season: season, episode: e))",
                                      detail: "Showing this episode first, then season packs that include it.", posterURL: show.image?.medium)
            } else if let season = intent.season ?? (intent.wantsSeasonPack ? show.latestAired?.season : nil) {
                target = (season, nil)
                answer = SearchAnswer(heading: "Full season", title: "\(show.name) · Season \(season)",
                                      detail: "Season packs first.", posterURL: show.image?.medium)
            }
        } else if let e = intent.episode {
            target = (intent.season ?? 1, e)
        } else if let season = intent.season {
            target = (season, nil)
        }
        if let m = movie {
            answer = SearchAnswer(heading: "Film", title: m.year.map { "\(m.title) (\($0))" } ?? m.title,
                                  detail: m.cast ?? "", posterURL: m.posterURL)
        }
        if intent.wantsLatest && target == nil {
            answer = SearchAnswer(heading: "Latest episode", title: title.capitalized,
                                  detail: "Couldn't find this show's episode list, so the newest uploads are shown first.", posterURL: nil)
        }

        let queries = SearchPlan.queries(intent: intent, officialTitle: show?.name ?? suggestion?.title, target: target,
                                         movieYear: movie?.year)
        let serverSources = Set([SourceID.torrentsCSV, .tpb, .nyaa].filter(isEnabled).map(\.rawValue))
        let useExt = isEnabled(.extTo)

        // Every query to the aggregator at once; ext.to (a web view) gets the most specific one.
        async let serverLists: [SearchOutcome] = withTaskGroup(of: (Int, SearchOutcome).self) { group in
            for (i, sq) in queries.enumerated() { group.addTask { (i, await Self.serverSearch(sq, allowed: serverSources)) } }
            var out = [SearchOutcome](repeating: SearchOutcome(results: [], errors: []), count: queries.count)
            for await (i, o) in group { out[i] = o }
            return out
        }
        async let ext = extSearch(queries.first ?? q, enabled: useExt)
        let lists = await serverLists
        let b = await ext
        let merged = SearchMerge.merge(lists.map(\.results) + [b.results])
        var errors: [String] = []
        for e in lists.flatMap(\.errors) + b.errors where !errors.contains(e) { errors.append(e) }

        var titles = [title]
        if let name = show?.name { titles.append(name) }
        if let name = suggestion?.title { titles.append(name) }
        var ranked = SearchRanker.rank(merged, intent: intent, titles: titles, target: target, knownYear: movie?.year,
                                       hideAdult: !defaults.bool(forKey: "showAdultResults"))
        if movie != nil, !ranked.isEmpty, ranked.prefix(5).allSatisfy({ ReleaseInfo.isCam($0.result.name) }) {
            answer?.detail = "Only cinema recordings (CAM) so far. It's probably still in theaters; better copies appear when it's released at home."
        }
        if intent.wantsLatest && target == nil {
            ranked.sort { ($0.result.addedUnix ?? 0) > ($1.result.addedUnix ?? 0) }
        }
        let results: [SearchResult]
        if ranked.isEmpty {
            // Nothing matched the title: show what came back rather than an empty page, minus the dangerous files.
            // When the title is known, unrelated namesakes are noise: show nothing rather than them.
            let showAdult = defaults.bool(forKey: "showAdultResults")
            results = (movie != nil || show != nil) ? [] : merged.filter { !SearchRanker.isJunk($0.name) && (showAdult || !SearchRanker.isAdult($0.name)) }
            if !results.isEmpty { errors.append("None of these clearly match “\(title)”. Check the spelling.") }
            if movie != nil { answer?.detail = "No copies of this film are shared yet. Check back once it's released at home." }
        } else {
            results = ranked.map(\.result)
        }
        return SearchOutcome(results: results, errors: errors, answer: answer,
                             exactIDs: Set(ranked.filter(\.exact).map(\.result.id)))
    }

    nonisolated static func lookUpTitles(_ title: String) async -> [TitleSuggestion] {
        guard let url = TitleSuggestion.url(for: title) else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue("Latto", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        return TitleSuggestion.parse(data)
    }

    /// TVMaze is free and keyless. Only trusted when its name is the same title, so a
    /// movie name doesn't get swapped for some similarly named show.
    nonisolated static func lookUpShow(_ title: String) async -> TVShowInfo? {
        var req = URLRequest(url: TVShowInfo.searchURL(title), timeoutInterval: 6)
        req.setValue("Latto", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let show = try? JSONDecoder().decode(TVShowInfo.self, from: data) else { return nil }
        func key(_ s: String) -> String {
            var c = SearchRanker.compact(s)
            if c.hasPrefix("the") && c.count > 5 { c.removeFirst(3) }
            return c
        }
        return key(show.name) == key(title) ? show : nil
    }

    nonisolated static func episodeLine(_ ep: TVShowInfo.Episode, upcoming: TVShowInfo.Episode?) -> String {
        var parts: [String] = []
        if let n = ep.name, !n.isEmpty { parts.append("“\(n)”") }
        if let d = ep.airdate, let date = ISO8601DateFormatter.dayOnly.date(from: d) {
            parts.append("aired " + date.formatted(.dateTime.day().month(.abbreviated).year()))
        }
        if let next = upcoming, let n = next.number, let d = next.airdate, let date = ISO8601DateFormatter.dayOnly.date(from: d) {
            parts.append("next: \(SearchPlan.code(season: next.season, episode: n)) on " + date.formatted(.dateTime.day().month(.abbreviated)))
        }
        return parts.joined(separator: " · ")
    }

    nonisolated static func serverSearch(_ q: String, allowed: Set<String>) async -> SearchOutcome {
        if allowed.isEmpty { return SearchOutcome(results: [], errors: []) }
        var c = URLComponents(url: Config.supabaseURL.appendingPathComponent("functions/v1/latto-search"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "q", value: q)]
        var req = URLRequest(url: c.url!, timeoutInterval: 25)
        req.setValue(Config.supabasePublishableKey, forHTTPHeaderField: "apikey")
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let decoded = try JSONDecoder().decode(SearchResponse.self, from: data)
            let filtered = decoded.results.compactMap { r -> SearchResult? in
                let sources = r.source.components(separatedBy: ", ").filter { allowed.contains($0) }
                guard !sources.isEmpty else { return nil }
                var copy = r
                copy.source = sources.joined(separator: ", ")
                return copy
            }
            return SearchOutcome(results: filtered, errors: decoded.errors ?? [])
        } catch {
            return SearchOutcome(results: [], errors: ["Latto search server: \(error.localizedDescription)"])
        }
    }

    private func extSearch(_ q: String, enabled: Bool) async -> SearchOutcome {
        guard enabled else { return SearchOutcome(results: [], errors: []) }
        do {
            let rows = try await ExtToScraper.shared.search(q)
            return SearchOutcome(results: rows.compactMap { $0.toResult(source: SourceID.extTo.rawValue) }, errors: [])
        } catch ExtToScraper.ScrapeError.challenge {
            return SearchOutcome(results: [], errors: ["ext.to needs a one-time check. Open the Browse tab, let ext.to load, then search again."])
        } catch {
            return SearchOutcome(results: [], errors: ["ext.to: \(error.localizedDescription)"])
        }
    }
}

extension ISO8601DateFormatter {
    /// "2026-11-10"
    static let dayOnly: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withFullDate]
        return f
    }()
}
