import Foundation
import LattoCore

/// Scores search results for "will this actually play": a live seeder count from the
/// trackers, the release's format, and what happened when you opened it before.
@MainActor
final class PlayabilityService: ObservableObject {
    @Published private(set) var live: [String: SwarmCount] = [:]
    @Published private(set) var checking = false
    @Published private(set) var outcomes: [String: PlayOutcome] = PlayOutcomes.all()

    /// Counts from the last few minutes, shared between searches.
    private static var cache: [String: (SwarmCount, Date)] = [:]
    private static let maxAge: TimeInterval = 600

    static var vlcAvailable: Bool {
        #if canImport(VLCKitSPM)
        return true
        #else
        return false
        #endif
    }

    /// Asks the trackers about every result that has an info-hash.
    func check(_ results: [SearchResult]) async {
        outcomes = PlayOutcomes.all()
        let now = Date()
        var known: [String: SwarmCount] = [:]
        var missing: [String] = []
        for h in Set(results.compactMap { $0.infoHash?.lowercased() }) {
            if let (c, at) = Self.cache[h], now.timeIntervalSince(at) < Self.maxAge { known[h] = c } else { missing.append(h) }
        }
        live = known
        guard !missing.isEmpty else { return }
        checking = true
        let fresh = await SwarmProbe.check(missing)
        for (h, c) in fresh { Self.cache[h] = (c, Date()) }
        live.merge(fresh) { _, new in new }
        checking = false
        DebugLog.log("playability: asked \(missing.count), trackers answered for \(fresh.count)")
    }

    func refreshOutcomes() { outcomes = PlayOutcomes.all() }

    func score(_ r: SearchResult) -> Playability {
        let h = r.infoHash?.lowercased()
        return Playability.assess(name: r.name, sizeBytes: r.sizeBytes, listedSeeders: r.seeders, listedLeechers: r.leechers,
                                  live: h.flatMap { live[$0] }, history: h.flatMap { outcomes[$0] },
                                  vlcAvailable: Self.vlcAvailable)
    }

    /// True while this result's live count is still being fetched.
    func isPending(_ r: SearchResult) -> Bool {
        guard checking, let h = r.infoHash?.lowercased() else { return false }
        return live[h] == nil
    }
}
