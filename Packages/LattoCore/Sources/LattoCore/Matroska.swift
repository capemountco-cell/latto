import Foundation

/// Minimal Matroska (MKV/WebM) reader: enough to find the tracks, the cue index and
/// the frames inside clusters, so files can be repackaged for AVPlayer and AirPlay.
public enum MatroskaError: Error, Equatable {
    case notMatroska
    case truncated
    case needMore(Int)
    case unsupported(String)
}

enum EBMLID {
    static let ebml: UInt32 = 0x1A45DFA3
    static let segment: UInt32 = 0x18538067
    static let seekHead: UInt32 = 0x114D9B74
    static let seek: UInt32 = 0x4DBB
    static let seekID: UInt32 = 0x53AB
    static let seekPosition: UInt32 = 0x53AC
    static let info: UInt32 = 0x1549A966
    static let timecodeScale: UInt32 = 0x2AD7B1
    static let duration: UInt32 = 0x4489
    static let tracks: UInt32 = 0x1654AE6B
    static let trackEntry: UInt32 = 0xAE
    static let trackNumber: UInt32 = 0xD7
    static let trackType: UInt32 = 0x83
    static let codecID: UInt32 = 0x86
    static let codecPrivate: UInt32 = 0x63A2
    static let defaultDuration: UInt32 = 0x23E383
    static let flagDefault: UInt32 = 0x88
    static let language: UInt32 = 0x22B59C
    static let trackName: UInt32 = 0x536E
    static let video: UInt32 = 0xE0
    static let pixelWidth: UInt32 = 0xB0
    static let pixelHeight: UInt32 = 0xBA
    static let audio: UInt32 = 0xE1
    static let samplingFrequency: UInt32 = 0xB5
    static let channels: UInt32 = 0x9F
    static let contentEncodings: UInt32 = 0x6D80
    static let cues: UInt32 = 0x1C53BB6B
    static let cuePoint: UInt32 = 0xBB
    static let cueTime: UInt32 = 0xB3
    static let cueTrackPositions: UInt32 = 0xB7
    static let cueTrack: UInt32 = 0xF7
    static let cueClusterPosition: UInt32 = 0xF1
    static let cluster: UInt32 = 0x1F43B675
    static let timecode: UInt32 = 0xE7
    static let simpleBlock: UInt32 = 0xA3
    static let blockGroup: UInt32 = 0xA0
    static let block: UInt32 = 0xA1
    static let referenceBlock: UInt32 = 0xFB
    static let void: UInt32 = 0xEC
    static let crc32: UInt32 = 0xBF
    static let tags: UInt32 = 0x1254C367
    static let chapters: UInt32 = 0x1043A770
    static let attachments: UInt32 = 0x1941A469
}

/// A cursor over EBML bytes.
struct EBMLReader {
    let bytes: [UInt8]
    var pos: Int

    init(_ bytes: [UInt8], pos: Int = 0) {
        self.bytes = bytes
        self.pos = pos
    }

    var atEnd: Bool { pos >= bytes.count }

    /// Element ID with its length marker kept, as the spec writes IDs.
    mutating func readID() throws -> UInt32 {
        guard pos < bytes.count else { throw MatroskaError.truncated }
        let first = bytes[pos]
        let len = first.leadingZeroBitCount + 1
        guard len <= 4 else { throw MatroskaError.notMatroska }
        guard pos + len <= bytes.count else { throw MatroskaError.truncated }
        var v: UInt32 = 0
        for i in 0..<len { v = (v << 8) | UInt32(bytes[pos + i]) }
        pos += len
        return v
    }

    /// Size or other variable-length integer with the marker removed. nil means "unknown size".
    mutating func readVint() throws -> UInt64? {
        guard pos < bytes.count else { throw MatroskaError.truncated }
        let first = bytes[pos]
        guard first != 0 else { throw MatroskaError.notMatroska }
        let len = first.leadingZeroBitCount + 1
        guard pos + len <= bytes.count else { throw MatroskaError.truncated }
        var v = UInt64(first & (0xFF >> len))
        var allOnes = v == UInt64(0xFF >> len)
        for i in 1..<len {
            let b = bytes[pos + i]
            if b != 0xFF { allOnes = false }
            v = (v << 8) | UInt64(b)
        }
        pos += len
        return allOnes ? nil : v
    }

    /// Reads an element header. Returns id, size (nil = unknown) and the data start.
    mutating func readHeader() throws -> (id: UInt32, size: Int?, dataStart: Int) {
        let id = try readID()
        let size = try readVint()
        return (id, size.map { Int(clamping: $0) }, pos)
    }

    func uint(_ start: Int, _ size: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<min(size, 8) { v = (v << 8) | UInt64(bytes[start + i]) }
        return v
    }

    func float(_ start: Int, _ size: Int) -> Double {
        if size == 4 { return Double(Float(bitPattern: UInt32(truncatingIfNeeded: uint(start, 4)))) }
        if size == 8 { return Double(bitPattern: uint(start, 8)) }
        return 0
    }

    func string(_ start: Int, _ size: Int) -> String {
        let slice = bytes[start..<(start + size)]
        let trimmed = slice.prefix { $0 != 0 }
        return String(decoding: trimmed, as: UTF8.self)
    }

    func data(_ start: Int, _ size: Int) -> [UInt8] { Array(bytes[start..<(start + size)]) }

    /// Calls `body` for each child of a master element spanning [start, end).
    static func children(_ bytes: [UInt8], from start: Int, to end: Int, _ body: (UInt32, Int, Int) throws -> Void) throws {
        var r = EBMLReader(bytes, pos: start)
        while r.pos < end {
            let h = try r.readHeader()
            guard let size = h.size else { throw MatroskaError.unsupported("unknown-size element inside a header") }
            guard h.dataStart + size <= bytes.count else { throw MatroskaError.truncated }
            try body(h.id, h.dataStart, size)
            r.pos = h.dataStart + size
        }
    }
}

public struct MatroskaTrack: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case video, audio, subtitle, other }
    public var number: Int
    public var kind: Kind
    public var codecID: String
    public var codecPrivate: [UInt8]
    public var defaultDurationNs: UInt64?
    public var isDefault: Bool
    public var language: String
    public var name: String
    public var width: Int
    public var height: Int
    public var sampleRate: Double
    public var channels: Int
    public var hasContentEncoding: Bool
}

public struct MatroskaCue: Equatable, Sendable {
    /// In Matroska ticks (TimecodeScale nanoseconds each).
    public var time: Int64
    /// Absolute byte offset of the cluster in the file.
    public var clusterOffset: Int64
}

/// Everything before the first cluster: timing, tracks and where the cue index lives.
public struct MatroskaHeader: Sendable {
    public var segmentDataStart: Int64
    /// End of the segment in the file (nil if the segment size is unknown).
    public var segmentEnd: Int64?
    public var timecodeScale: UInt64 = 1_000_000
    public var duration: Double = 0
    public var tracks: [MatroskaTrack] = []
    /// Absolute offset of the Cues element, if the seek head names one.
    public var cuesOffset: Int64?
    /// Absolute offset of the first cluster.
    public var firstClusterOffset: Int64?

    public var durationSeconds: Double { duration * Double(timecodeScale) / 1e9 }

    public func seconds(ticks: Int64) -> Double { Double(ticks) * Double(timecodeScale) / 1e9 }

    /// Parses from the start of the file. Throws `.needMore(n)` if `n` bytes are needed.
    public static func parse(_ data: Data) throws -> MatroskaHeader {
        let bytes = [UInt8](data)
        var r = EBMLReader(bytes)
        let ebml = try r.readHeader()
        guard ebml.id == EBMLID.ebml, let ebmlSize = ebml.size else { throw MatroskaError.notMatroska }
        r.pos = ebml.dataStart + ebmlSize
        guard r.pos < bytes.count else { throw MatroskaError.needMore(r.pos + 4096) }
        let seg = try r.readHeader()
        guard seg.id == EBMLID.segment else { throw MatroskaError.notMatroska }
        var header = MatroskaHeader(segmentDataStart: Int64(seg.dataStart))
        if let s = seg.size { header.segmentEnd = Int64(seg.dataStart + s) }
        var sawTracks = false
        while true {
            if r.pos + 12 > bytes.count { throw MatroskaError.needMore(max(bytes.count * 2, r.pos + 65536)) }
            let start = r.pos
            let h = try r.readHeader()
            if h.id == EBMLID.cluster {
                header.firstClusterOffset = Int64(start)
                break
            }
            guard let size = h.size else { throw MatroskaError.unsupported("unknown-size top-level element") }
            let needsBody = [EBMLID.seekHead, EBMLID.info, EBMLID.tracks, EBMLID.cues].contains(h.id)
            if needsBody && h.dataStart + size > bytes.count { throw MatroskaError.needMore(h.dataStart + size + 4096) }
            switch h.id {
            case EBMLID.seekHead:
                try EBMLReader.children(bytes, from: h.dataStart, to: h.dataStart + size) { id, s, n in
                    guard id == EBMLID.seek else { return }
                    var target: UInt32 = 0
                    var position: UInt64?
                    try EBMLReader.children(bytes, from: s, to: s + n) { cid, cs, cn in
                        let rr = EBMLReader(bytes)
                        if cid == EBMLID.seekID { target = UInt32(truncatingIfNeeded: rr.uint(cs, cn)) }
                        if cid == EBMLID.seekPosition { position = rr.uint(cs, cn) }
                    }
                    if target == EBMLID.cues, let p = position { header.cuesOffset = header.segmentDataStart + Int64(p) }
                }
            case EBMLID.info:
                try EBMLReader.children(bytes, from: h.dataStart, to: h.dataStart + size) { id, s, n in
                    let rr = EBMLReader(bytes)
                    if id == EBMLID.timecodeScale { header.timecodeScale = max(1, rr.uint(s, n)) }
                    if id == EBMLID.duration { header.duration = rr.float(s, n) }
                }
            case EBMLID.tracks:
                header.tracks = try parseTracks(bytes, from: h.dataStart, to: h.dataStart + size)
                sawTracks = true
            case EBMLID.cues:
                header.cuesOffset = Int64(start)
            default:
                break
            }
            r.pos = h.dataStart + size
            if let end = header.segmentEnd, Int64(r.pos) >= end { break }
        }
        guard sawTracks else { throw MatroskaError.unsupported("no track list before the first cluster") }
        return header
    }

    static func parseTracks(_ bytes: [UInt8], from start: Int, to end: Int) throws -> [MatroskaTrack] {
        var tracks: [MatroskaTrack] = []
        try EBMLReader.children(bytes, from: start, to: end) { id, s, n in
            guard id == EBMLID.trackEntry else { return }
            var t = MatroskaTrack(number: 0, kind: .other, codecID: "", codecPrivate: [], defaultDurationNs: nil,
                                  isDefault: true, language: "eng", name: "", width: 0, height: 0,
                                  sampleRate: 8000, channels: 1, hasContentEncoding: false)
            try EBMLReader.children(bytes, from: s, to: s + n) { cid, cs, cn in
                let rr = EBMLReader(bytes)
                switch cid {
                case EBMLID.trackNumber: t.number = Int(rr.uint(cs, cn))
                case EBMLID.trackType:
                    switch rr.uint(cs, cn) {
                    case 1: t.kind = .video
                    case 2: t.kind = .audio
                    case 17: t.kind = .subtitle
                    default: t.kind = .other
                    }
                case EBMLID.codecID: t.codecID = rr.string(cs, cn)
                case EBMLID.codecPrivate: t.codecPrivate = rr.data(cs, cn)
                case EBMLID.defaultDuration: t.defaultDurationNs = rr.uint(cs, cn)
                case EBMLID.flagDefault: t.isDefault = rr.uint(cs, cn) != 0
                case EBMLID.language: t.language = rr.string(cs, cn)
                case EBMLID.trackName: t.name = rr.string(cs, cn)
                case EBMLID.contentEncodings: t.hasContentEncoding = true
                case EBMLID.video:
                    try EBMLReader.children(bytes, from: cs, to: cs + cn) { vid, vs, vn in
                        if vid == EBMLID.pixelWidth { t.width = Int(rr.uint(vs, vn)) }
                        if vid == EBMLID.pixelHeight { t.height = Int(rr.uint(vs, vn)) }
                    }
                case EBMLID.audio:
                    try EBMLReader.children(bytes, from: cs, to: cs + cn) { aid, as_, an in
                        if aid == EBMLID.samplingFrequency { t.sampleRate = rr.float(as_, an) }
                        if aid == EBMLID.channels { t.channels = Int(rr.uint(as_, an)) }
                    }
                default: break
                }
            }
            tracks.append(t)
        }
        return tracks
    }

    /// Parses a Cues element (starting at its ID) into cue points for one track.
    public func parseCues(_ data: Data, track: Int) throws -> [MatroskaCue] {
        let bytes = [UInt8](data)
        var r = EBMLReader(bytes)
        let h = try r.readHeader()
        guard h.id == EBMLID.cues, let size = h.size else { throw MatroskaError.unsupported("no cue index") }
        guard h.dataStart + size <= bytes.count else { throw MatroskaError.needMore(h.dataStart + size) }
        var cues: [MatroskaCue] = []
        try EBMLReader.children(bytes, from: h.dataStart, to: h.dataStart + size) { id, s, n in
            guard id == EBMLID.cuePoint else { return }
            var time: Int64 = 0
            var position: Int64?
            try EBMLReader.children(bytes, from: s, to: s + n) { cid, cs, cn in
                let rr = EBMLReader(bytes)
                if cid == EBMLID.cueTime { time = Int64(rr.uint(cs, cn)) }
                if cid == EBMLID.cueTrackPositions {
                    var trackNo = 0
                    var pos: Int64?
                    try EBMLReader.children(bytes, from: cs, to: cs + cn) { pid, ps, pn in
                        if pid == EBMLID.cueTrack { trackNo = Int(rr.uint(ps, pn)) }
                        if pid == EBMLID.cueClusterPosition { pos = Int64(rr.uint(ps, pn)) }
                    }
                    if trackNo == track, let p = pos { position = p }
                }
            }
            if let p = position { cues.append(MatroskaCue(time: time, clusterOffset: segmentDataStart + p)) }
        }
        cues.sort { $0.time < $1.time }
        // Several cue points can name one cluster; keep the first of each.
        var seen = Set<Int64>()
        return cues.filter { seen.insert($0.clusterOffset).inserted }
    }
}

/// One coded frame from a cluster.
public struct MatroskaFrame: Sendable {
    public var track: Int
    /// Presentation time in Matroska ticks.
    public var time: Int64
    public var keyframe: Bool
    public var data: Data
}

public enum MatroskaClusters {
    /// Parses consecutive clusters from `data` (which starts at a cluster boundary).
    /// Stops quietly at a truncated cluster when `allowPartial` is set; frames from
    /// complete blocks before the cut are still returned.
    public static func frames(in data: Data, allowPartial: Bool = false) throws -> [MatroskaFrame] {
        let bytes = [UInt8](data)
        var out: [MatroskaFrame] = []
        var r = EBMLReader(bytes)
        while r.pos < bytes.count {
            let h: (id: UInt32, size: Int?, dataStart: Int)
            do { h = try r.readHeader() } catch { if allowPartial { break } else { throw error } }
            if h.id != EBMLID.cluster {
                // Cues, tags and the like can sit between or after clusters.
                guard let s = h.size else { break }
                r.pos = h.dataStart + s
                continue
            }
            let end = h.size.map { h.dataStart + $0 } ?? bytes.count
            if end > bytes.count && !allowPartial { throw MatroskaError.truncated }
            try parseCluster(bytes, from: h.dataStart, to: min(end, bytes.count), into: &out)
            r.pos = end
        }
        return out
    }

    static func parseCluster(_ bytes: [UInt8], from start: Int, to end: Int, into out: inout [MatroskaFrame]) throws {
        var r = EBMLReader(bytes, pos: start)
        var clusterTime: Int64 = 0
        while r.pos < end {
            let before = r.pos
            guard let h = try? r.readHeader() else { return }
            guard let size = h.size else {
                // An unknown-size cluster ends where the next one starts.
                if h.id == EBMLID.cluster { r.pos = before; return }
                return
            }
            if h.id == EBMLID.cluster { r.pos = before; return }
            if h.dataStart + size > end { return }
            switch h.id {
            case EBMLID.timecode:
                clusterTime = Int64(r.uint(h.dataStart, size))
            case EBMLID.simpleBlock:
                try parseBlock(bytes, from: h.dataStart, size: size, clusterTime: clusterTime, simple: true, referenced: false, into: &out)
            case EBMLID.blockGroup:
                var blockStart = -1
                var blockSize = 0
                var referenced = false
                try EBMLReader.children(bytes, from: h.dataStart, to: h.dataStart + size) { id, s, n in
                    if id == EBMLID.block { blockStart = s; blockSize = n }
                    if id == EBMLID.referenceBlock { referenced = true }
                }
                if blockStart >= 0 {
                    try parseBlock(bytes, from: blockStart, size: blockSize, clusterTime: clusterTime, simple: false, referenced: referenced, into: &out)
                }
            default:
                break
            }
            r.pos = h.dataStart + size
        }
    }

    static func parseBlock(_ bytes: [UInt8], from start: Int, size: Int, clusterTime: Int64, simple: Bool, referenced: Bool, into out: inout [MatroskaFrame]) throws {
        var r = EBMLReader(bytes, pos: start)
        let end = start + size
        guard let track = try r.readVint() else { return }
        guard r.pos + 3 <= end else { return }
        let rel = Int16(bitPattern: UInt16(bytes[r.pos]) << 8 | UInt16(bytes[r.pos + 1]))
        let flags = bytes[r.pos + 2]
        r.pos += 3
        let keyframe = simple ? (flags & 0x80) != 0 : !referenced
        let time = clusterTime + Int64(rel)
        let lacing = (flags >> 1) & 0x03
        if lacing == 0 {
            out.append(MatroskaFrame(track: Int(track), time: time, keyframe: keyframe, data: Data(bytes[r.pos..<end])))
            return
        }
        guard r.pos < end else { return }
        let count = Int(bytes[r.pos]) + 1
        r.pos += 1
        var sizes: [Int] = []
        switch lacing {
        case 1: // Xiph
            for _ in 0..<(count - 1) {
                var s = 0
                while true {
                    guard r.pos < end else { throw MatroskaError.truncated }
                    let b = Int(bytes[r.pos]); r.pos += 1
                    s += b
                    if b != 255 { break }
                }
                sizes.append(s)
            }
        case 3: // EBML
            guard let first = try r.readVint() else { throw MatroskaError.truncated }
            var prev = Int(first)
            sizes.append(prev)
            for _ in 1..<max(1, count - 1) where count > 2 {
                let lenStart = r.pos
                guard let raw = try r.readVint() else { throw MatroskaError.truncated }
                let len = r.pos - lenStart
                let bias = (1 << (7 * len - 1)) - 1
                prev += Int(raw) - bias
                sizes.append(prev)
            }
        case 2: // fixed
            let each = (end - r.pos) / count
            sizes = Array(repeating: each, count: count - 1)
        default:
            return
        }
        let used = sizes.reduce(0, +)
        sizes.append(end - r.pos - used)
        for (i, s) in sizes.enumerated() {
            guard s >= 0, r.pos + s <= end else { throw MatroskaError.truncated }
            // Laced frames share the block time; the remuxer spaces them by frame duration.
            var f = MatroskaFrame(track: Int(track), time: time, keyframe: keyframe, data: Data(bytes[r.pos..<(r.pos + s)]))
            if i > 0 { f.keyframe = keyframe }
            out.append(f)
            r.pos += s
        }
    }
}
