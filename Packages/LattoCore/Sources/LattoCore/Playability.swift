import Foundation

/// How a release's video and audio will play in Latto, read from its name.
public struct ReleaseFormat: Equatable, Sendable {
    public enum Video: String, Sendable { case h264 = "H.264", hevc = "HEVC", hevc10 = "HEVC 10-bit", av1 = "AV1", xvid = "XviD", unknown = "" }
    public enum Audio: String, Sendable { case aac = "AAC", ac3 = "AC3", eac3 = "E-AC3", dts = "DTS", truehd = "TrueHD", flac = "FLAC", opus = "Opus", unknown = "" }
    public enum Container: String, Sendable { case mp4 = "MP4", mkv = "MKV", avi = "AVI", unknown = "" }

    public var video: Video
    public var audio: Audio
    public var container: Container
    /// A full-disc remux or an ISO: huge, high-bitrate, often with lossless audio.
    public var isRemux: Bool

    public static func parse(_ name: String) -> ReleaseFormat {
        let n = " " + name.lowercased().replacingOccurrences(of: "_", with: ".") + " "
        func has(_ words: String...) -> Bool {
            words.contains { w in
                // Word-ish match: the token must not run into other letters or digits.
                var from = n.startIndex
                while let r = n.range(of: w, range: from..<n.endIndex) {
                    let before = n[n.index(before: r.lowerBound)]
                    let after = r.upperBound < n.endIndex ? n[r.upperBound] : " "
                    if !before.isLetter && !before.isNumber && !after.isLetter && !after.isNumber { return true }
                    from = r.upperBound
                }
                return false
            }
        }
        var video: Video = .unknown
        if has("av1") { video = .av1 }
        else if has("x265", "h265", "h.265", "hevc") { video = has("10bit", "10-bit", "hdr", "hdr10", "dv", "dovi", "hi10") ? .hevc10 : .hevc }
        else if has("x264", "h264", "h.264", "avc") { video = .h264 }
        else if has("xvid", "divx") { video = .xvid }

        var audio: Audio = .unknown
        if has("truehd", "atmos") { audio = .truehd }
        else if has("dts", "dts-hd", "dtshd", "dts-x", "dts-ma") { audio = .dts }
        else if has("ddp", "ddp5.1", "dd+", "eac3", "e-ac3", "ddp5", "ddp2.0") { audio = .eac3 }
        else if has("ac3", "dd5.1", "dd2.0", "dd") { audio = .ac3 }
        else if has("flac") { audio = .flac }
        else if has("opus") { audio = .opus }
        else if has("aac", "aac2.0", "aac5.1") { audio = .aac }

        var container: Container = .unknown
        if n.contains(".mp4 ") || has("mp4") { container = .mp4 }
        else if n.contains(".mkv ") || has("mkv") { container = .mkv }
        else if n.contains(".avi ") || has("avi") { container = .avi }

        return ReleaseFormat(video: video, audio: audio, container: container,
                             isRemux: has("remux", "bdremux", "iso", "bdmv", "complete.bluray", "bd50", "bd25"))
    }

    /// True when Apple's own player can show it (straight, or after Latto's MKV → HLS remux).
    public var playsNatively: Bool {
        switch video {
        case .av1, .xvid: return false
        default: break
        }
        switch audio {
        case .dts, .truehd, .flac, .opus: return false
        default: break
        }
        return container != .avi
    }

    /// A short phrase for the row, e.g. "x265 10-bit · DTS → VLC".
    public var summary: String {
        let parts = [video.rawValue, audio.rawValue].filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }
}

/// A swarm count from the trackers, taken just now.
public struct SwarmCount: Equatable, Sendable {
    public var seeders: Int
    public var leechers: Int
    public var completed: Int
    public init(seeders: Int, leechers: Int, completed: Int = 0) {
        self.seeders = seeders
        self.leechers = leechers
        self.completed = completed
    }
}

/// What happened the last time this exact torrent was opened on this device.
public enum PlayOutcome: String, Codable, Sendable {
    /// Video frames played.
    case played
    /// Opened, waited, and closed before anything played.
    case stalled
    /// The stream or the player reported an error.
    case failed
}

/// A 0–100 estimate of whether a result will start playing soon, with the reasons.
public struct Playability: Equatable, Sendable {
    public enum Tier: Int, Comparable, Sendable {
        case dead = 0, slow, likely, great
        public static func < (a: Tier, b: Tier) -> Bool { a.rawValue < b.rawValue }
    }

    public var score: Int
    public var tier: Tier
    /// "Plays now", "Should play", "Slow start", "Won't play".
    public var label: String
    /// One line explaining the score: "142 seeding now · H.264 · plays directly".
    public var detail: String
    /// The seeders the score used, and whether they came from the trackers just now.
    public var seeders: Int
    public var isLive: Bool

    /// Scores a result.
    /// - Parameters:
    ///   - listedSeeders: the count the search site showed (can be days old).
    ///   - live: a count from the trackers just now, if the check answered.
    ///   - history: what happened when this torrent was opened before on this device.
    ///   - vlcAvailable: whether the build has the VLC player for formats Apple can't play.
    public static func assess(name: String, sizeBytes: Int64, listedSeeders: Int, listedLeechers: Int = 0,
                              live: SwarmCount? = nil, history: PlayOutcome? = nil,
                              vlcAvailable: Bool = true) -> Playability {
        let seeders = live?.seeders ?? listedSeeders
        let leechers = live?.leechers ?? listedLeechers
        let format = ReleaseFormat.parse(name)
        var reasons: [String] = []

        // Swarm: the main factor. 0 seeders and 0 leechers means no one has it.
        // log scale: 1 seeder ≈ 0.18, 5 ≈ 0.46, 20 ≈ 0.77, 50+ = 1.
        let swarm: Double
        if seeders <= 0 {
            // Leechers alone can sometimes finish a file between them, rarely.
            swarm = leechers > 3 ? 0.08 : 0
        } else {
            swarm = min(1, log10(Double(seeders) + 1) / log10(51))
        }
        if live != nil {
            reasons.append(seeders == 0 ? "no one seeding now" : "\(seeders) seeding now")
        } else {
            reasons.append(seeders == 0 ? "0 seeders listed" : "\(seeders) seeders listed")
        }

        // Size against the swarm: a 60 GB remux needs a big, fast swarm to stream.
        let gb = Double(sizeBytes) / 1_073_741_824
        var sizeFactor = 1.0
        if gb > 40 { sizeFactor = seeders >= 30 ? 0.85 : 0.6 }
        else if gb > 15 { sizeFactor = seeders >= 15 ? 0.92 : 0.75 }
        if format.isRemux { sizeFactor = min(sizeFactor, 0.8) }
        if sizeFactor < 0.8 { reasons.append("very large file") }

        // Format: formats Apple can't play go to VLC, which works but starts slower;
        // without VLC they don't play at all.
        var formatFactor = 1.0
        if !format.playsNatively {
            formatFactor = vlcAvailable ? 0.85 : 0.1
            reasons.append(vlcAvailable ? "\(format.summary.isEmpty ? "format" : format.summary) → VLC player" : "format not supported")
        } else if !format.summary.isEmpty {
            reasons.append(format.summary)
        }

        var score = swarm * 100 * sizeFactor * formatFactor

        // What actually happened here before beats any estimate.
        switch history {
        case .played?:
            score = max(score, 70) + 10
            reasons.insert("played before", at: 0)
        case .stalled?:
            score = min(score, 25)
            reasons.insert("didn't start last time", at: 0)
        case .failed?:
            score = min(score, 15)
            reasons.insert("failed last time", at: 0)
        case nil:
            break
        }

        let s = max(0, min(100, Int(score.rounded())))
        let tier: Tier
        let label: String
        switch s {
        case 70...: tier = .great; label = "Plays now"
        case 40..<70: tier = .likely; label = "Should play"
        case 12..<40: tier = .slow; label = "Slow start"
        default: tier = .dead; label = "Won't play"
        }
        return Playability(score: s, tier: tier, label: label, detail: reasons.joined(separator: " · "),
                           seeders: seeders, isLive: live != nil)
    }
}
