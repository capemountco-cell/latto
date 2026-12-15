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
}

/// Searches every enabled source at once: the Supabase aggregator (Torrents-CSV, TPB, Nyaa)
/// and ext.to, which is scraped on-device because it blocks servers.
@MainActor
final class SearchService {
    private let defaults = UserDefaults.standard

    func isEnabled(_ s: SourceID) -> Bool { defaults.object(forKey: s.settingsKey) as? Bool ?? true }

    func search(_ query: String) async -> SearchOutcome {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return SearchOutcome(results: [], errors: ["Type at least two characters."]) }
        let serverSources = Set([SourceID.torrentsCSV, .tpb, .nyaa].filter(isEnabled).map(\.rawValue))
        let useExt = isEnabled(.extTo)

        async let server = Self.serverSearch(q, allowed: serverSources)
        async let ext = extSearch(q, enabled: useExt)
        let a = await server
        let b = await ext
        return SearchOutcome(results: SearchMerge.merge([a.results, b.results]), errors: a.errors + b.errors)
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
