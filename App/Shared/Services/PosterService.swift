import Foundation
import LattoCore

/// Finds a cover for a torrent: the release name gives a title and year, IMDb's public
/// suggestions give the IMDb id, and kazaa's latto-posters function turns that into an
/// image (MoviePosterDB first, IMDb's own poster otherwise). The MoviePosterDB key never
/// leaves the server. Answers are remembered so each title is looked up once.
enum PosterService {
    private static let cacheKey = "posterCache.v1"
    private static let missMarker = "-"

    private static func cache() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: cacheKey) as? [String: String] ?? [:]
    }

    private static func remember(_ key: String, _ value: String) {
        var c = cache()
        if c.count > 500 { c.removeAll() }
        c[key] = value
        UserDefaults.standard.set(c, forKey: cacheKey)
    }

    /// A cover URL for a torrent or file name, or nil when nothing matches.
    static func cover(forRelease name: String) async -> String? {
        guard let intent = CoverLookup.intent(forRelease: name) else { return nil }
        let key = "\(SearchRanker.compact(intent.title))|\(intent.year.map(String.init) ?? "")|\(intent.kind == .show ? "s" : "")"
        if let hit = cache()[key] { return hit == missMarker ? nil : hit }

        let suggestions = await SearchService.lookUpTitles(intent.title)
        guard let match = TitleSuggestion.best(suggestions, for: intent) else {
            remember(key, missMarker)
            return nil
        }
        let url = await cover(imdbID: match.imdbID) ?? match.posterURL
        remember(key, url ?? missMarker)
        return url
    }

    /// Asks kazaa for the poster of an IMDb title.
    static func cover(imdbID: String) async -> String? {
        guard let url = CoverLookup.endpoint(base: Config.supabaseURL, imdbID: imdbID) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 12)
        req.setValue(Config.supabasePublishableKey, forHTTPHeaderField: "apikey")
        struct Answer: Decodable { var poster: String? }
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let a = try? JSONDecoder().decode(Answer.self, from: data),
              let p = a.poster, p.hasPrefix("http") else { return nil }
        return p
    }
}
