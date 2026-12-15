import Foundation

enum Config {
    /// Supabase project "kazaa". The publishable key is meant to ship in clients:
    /// it can only call the public search function and read rows that RLS exposes.
    static let supabaseURL = URL(string: "https://owmjaetntlnugtaelvkr.supabase.co")!
    static let supabasePublishableKey = "sb_publishable_CefXaO3ZU7sUQ2fhIsxl-g_ne1k313q"
    static let extToBase = URL(string: "https://ext.to")!

    static var appVersion: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(v) (\(b))"
    }
}

enum SourceID: String, CaseIterable, Identifiable {
    case extTo = "ext.to"
    case torrentsCSV = "Torrents-CSV"
    case tpb = "TPB"
    case nyaa = "Nyaa"
    var id: String { rawValue }
    var settingsKey: String { "source.\(rawValue)" }
    var subtitle: String {
        switch self {
        case .extTo: return "Searched on this device through the built-in browser"
        case .torrentsCSV: return "Open torrent index, via Latto's server"
        case .tpb: return "apibay, via Latto's server"
        case .nyaa: return "Anime and Asian media, via Latto's server"
        }
    }
}
