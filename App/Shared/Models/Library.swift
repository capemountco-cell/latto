import Foundation
import LattoCore

struct LibraryItem: Codable, Identifiable, Hashable {
    var id: String          // info-hash (hex)
    var title: String
    var magnet: String
    var posterURL: String?
    var sizeBytes: Int64?
    var fileIndex: Int?
    var fileName: String?
    var position: Double = 0
    var duration: Double = 0
    var addedAt: Date = Date()
    var lastPlayedAt: Date = Date()
    var isFavorite = false
    /// When it was added to favorites (nil for favorites saved before this was tracked).
    var favoritedAt: Date?

    var progress: Double { duration > 0 ? min(1, position / duration) : 0 }
    var isInProgress: Bool { position > 15 && (duration == 0 || position < duration - 60) }
    var initials: String {
        let words = title.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).prefix(2)
        return words.map { String($0.prefix(1)).uppercased() }.joined()
    }
}

/// The person's history, favourites and play positions, saved as JSON in Application Support.
@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var items: [LibraryItem] = []
    @Published private(set) var recentSearches: [String] = []
    private let url: URL

    struct Snapshot: Codable {
        var items: [LibraryItem]
        var recentSearches: [String]
    }

    init(directory: URL? = nil) {
        let dir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Latto", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("library.json")
        if let data = try? Data(contentsOf: url), let snap = try? JSONDecoder().decode(Snapshot.self, from: data) {
            items = snap.items
            recentSearches = snap.recentSearches
        }
    }

    var continueWatching: [LibraryItem] { items.filter(\.isInProgress).sorted { $0.lastPlayedAt > $1.lastPlayedAt } }
    /// Newest first: by when it was favorited or last played, whichever is later,
    /// so something just saved (and not yet watched) shows at the top.
    var favorites: [LibraryItem] {
        items.filter(\.isFavorite).sorted { max($0.favoritedAt ?? .distantPast, $0.lastPlayedAt) > max($1.favoritedAt ?? .distantPast, $1.lastPlayedAt) }
    }
    var history: [LibraryItem] { items.sorted { $0.lastPlayedAt > $1.lastPlayedAt } }

    func item(_ id: String) -> LibraryItem? { items.first { $0.id == id } }

    @discardableResult
    func recordPlay(magnet: MagnetLink, title: String, posterURL: String?, sizeBytes: Int64?) -> LibraryItem {
        let id = magnet.infoHashHex
        if let i = items.firstIndex(where: { $0.id == id }) {
            items[i].lastPlayedAt = Date()
            if items[i].posterURL == nil { items[i].posterURL = posterURL }
            if items[i].sizeBytes == nil { items[i].sizeBytes = sizeBytes }
            save()
            return items[i]
        }
        let item = LibraryItem(id: id, title: title, magnet: magnet.uriString, posterURL: posterURL, sizeBytes: sizeBytes)
        items.insert(item, at: 0)
        save()
        return item
    }

    func setPoster(_ id: String, url: String) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].posterURL == nil else { return }
        items[i].posterURL = url
        save()
    }

    /// Looks up covers for saved items that have none, a few at a time.
    func fillMissingPosters() async {
        let missing = items.filter { $0.posterURL == nil }.prefix(24)
        for item in missing {
            if let url = await PosterService.cover(forRelease: item.title) { setPoster(item.id, url: url) }
        }
    }

    func updateTitle(_ id: String, title: String) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].title != title else { return }
        items[i].title = title
        save()
    }

    func updatePlayback(_ id: String, fileIndex: Int?, fileName: String?, position: Double, duration: Double) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].fileIndex = fileIndex
        items[i].fileName = fileName
        if position.isFinite { items[i].position = max(0, position) }
        if duration.isFinite && duration > 0 { items[i].duration = duration }
        items[i].lastPlayedAt = Date()
        save()
    }

    func toggleFavorite(_ id: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].isFavorite.toggle()
        items[i].favoritedAt = items[i].isFavorite ? Date() : nil
        save()
    }

    func addFavorite(magnet: MagnetLink, title: String, sizeBytes: Int64?) {
        let item = recordPlay(magnet: magnet, title: title, posterURL: nil, sizeBytes: sizeBytes)
        if !item.isFavorite { toggleFavorite(item.id) }
    }

    func remove(_ id: String) {
        items.removeAll { $0.id == id }
        save()
    }

    func clearHistory() {
        items.removeAll { !$0.isFavorite }
        save()
    }

    func addRecentSearch(_ q: String) {
        let t = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        recentSearches.removeAll { $0.caseInsensitiveCompare(t) == .orderedSame }
        recentSearches.insert(t, at: 0)
        recentSearches = Array(recentSearches.prefix(8))
        save()
    }

    func clearRecentSearches() {
        recentSearches = []
        save()
    }

    private func save() {
        let snap = Snapshot(items: items, recentSearches: recentSearches)
        if let data = try? JSONEncoder().encode(snap) { try? data.write(to: url, options: .atomic) }
    }
}


/// Search results the person has opened, so they stay marked in every later search.
/// Keyed by info-hash when known (matches the library), else by the result's id.
enum OpenedResults {
    private static let key = "openedResults.v1"

    static func all() -> [String: Date] {
        let raw = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        return raw.mapValues { Date(timeIntervalSince1970: $0) }
    }

    static func mark(_ id: String) {
        var raw = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        raw[id.lowercased()] = Date().timeIntervalSince1970
        if raw.count > 1000 {
            for old in raw.sorted(by: { $0.value < $1.value }).prefix(raw.count - 1000) { raw[old.key] = nil }
        }
        UserDefaults.standard.set(raw, forKey: key)
    }
}

/// Whether each torrent actually played on this device (info-hash → outcome), used to
/// score search results: something that failed for you before is marked as such.
enum PlayOutcomes {
    private static let key = "playOutcomes.v1"

    static func all() -> [String: PlayOutcome] {
        let raw = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        return raw.compactMapValues { PlayOutcome(rawValue: $0) }
    }

    static func record(_ hash: String, _ outcome: PlayOutcome) {
        var raw = UserDefaults.standard.dictionary(forKey: key) as? [String: String] ?? [:]
        let h = hash.lowercased()
        // Once something has played, a later slow start doesn't make it "failed".
        if raw[h] == PlayOutcome.played.rawValue && outcome != .played { return }
        raw[h] = outcome.rawValue
        if raw.count > 2000 { raw.removeValue(forKey: raw.keys.first!) }
        UserDefaults.standard.set(raw, forKey: key)
    }
}
