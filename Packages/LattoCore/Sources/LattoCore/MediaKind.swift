import Foundation

public enum MediaKind: String, Sendable {
    case video, audio, subtitle, image, other

    static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "mkv", "avi", "webm", "wmv", "flv", "ts", "m2ts", "mts", "mpg", "mpeg", "ogv", "3gp", "divx", "vob", "hevc"]
    static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "flac", "wav", "ogg", "opus", "alac", "aiff", "wma"]
    static let subtitleExtensions: Set<String> = ["srt", "vtt", "ass", "ssa", "sub"]
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp"]
    /// Containers AVFoundation plays natively; everything else needs VLC.
    static let nativeExtensions: Set<String> = ["mp4", "m4v", "mov", "mp3", "m4a", "aac", "wav", "aiff", "3gp"]

    public init(fileName: String) {
        let ext = (fileName as NSString).pathExtension.lowercased()
        if MediaKind.videoExtensions.contains(ext) { self = .video }
        else if MediaKind.audioExtensions.contains(ext) { self = .audio }
        else if MediaKind.subtitleExtensions.contains(ext) { self = .subtitle }
        else if MediaKind.imageExtensions.contains(ext) { self = .image }
        else { self = .other }
    }

    public var isPlayable: Bool { self == .video || self == .audio }

    public static func isNativelyPlayable(fileName: String) -> Bool {
        nativeExtensions.contains((fileName as NSString).pathExtension.lowercased())
    }

    public static func mimeType(fileName: String) -> String {
        switch (fileName as NSString).pathExtension.lowercased() {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "avi": return "video/x-msvideo"
        case "ts", "m2ts", "mts": return "video/mp2t"
        case "mpg", "mpeg": return "video/mpeg"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "aac": return "audio/aac"
        case "flac": return "audio/flac"
        case "wav": return "audio/wav"
        case "ogg", "opus": return "audio/ogg"
        case "srt": return "application/x-subrip"
        case "vtt": return "text/vtt"
        default: return "application/octet-stream"
        }
    }
}

public enum ByteFormat {
    public static func string(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return f.string(fromByteCount: bytes)
    }

    public static func rate(_ bytesPerSecond: Double) -> String {
        string(Int64(bytesPerSecond)) + "/s"
    }
}

/// Pulls a short quality label out of a release name ("2160p", "1080p", …).
public enum ReleaseInfo {
    /// Filmed in a cinema: watchable, but nowhere near a real release.
    public static func isCam(_ name: String) -> Bool {
        name.lowercased().range(of: #"\b(?:hd)?cam(?:rip)?\b|\bhdts\b|\btelesync\b|\bhd-?ts\b|\bts(?:rip)?\b(?=.*(?:x264|xvid|h264|720p|1080p))"#, options: .regularExpression) != nil
    }

    public static func quality(in name: String) -> String? {
        if isCam(name) { return "CAM" }
        let lower = name.lowercased()
        if lower.contains("2160p") || lower.contains("4k") || lower.contains("uhd") { return "4K" }
        if lower.contains("1080p") { return "1080p" }
        if lower.contains("720p") { return "720p" }
        if lower.contains("480p") { return "480p" }
        return nil
    }

    public static func isLikelyVideo(_ name: String) -> Bool {
        let lower = name.lowercased()
        if quality(in: name) != nil { return true }
        let markers = ["x264", "x265", "h264", "h.264", "hevc", "bluray", "brrip", "bdrip", "web-dl", "webrip", "hdtv", "dvdrip", ".mkv", ".mp4", ".avi", "s0", "e0"]
        return markers.contains { lower.contains($0) }
    }
}
