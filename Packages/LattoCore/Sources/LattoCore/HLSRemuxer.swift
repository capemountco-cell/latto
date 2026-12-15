import Foundation

/// Random-access bytes of one file (a torrent file being streamed, or a local file in tests).
public protocol ByteSource: Sendable {
    var length: Int64 { get }
    /// Returns up to `length` bytes at `offset`; fewer only at the end of the file.
    func read(offset: Int64, length: Int) async throws -> Data
}

public struct FileByteSource: ByteSource {
    public let url: URL
    public let length: Int64
    public init(url: URL) throws {
        self.url = url
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        length = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }
    public func read(offset: Int64, length: Int) async throws -> Data {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        try h.seek(toOffset: UInt64(offset))
        return try h.read(upToCount: length) ?? Data()
    }
}

/// Repackages a Matroska file (H.264/HEVC with AAC, AC-3 or E-AC-3) as HLS with
/// fragmented MP4 segments, without re-encoding, so AVPlayer can play it and send it over AirPlay.
public final class HLSRemuxer: @unchecked Sendable {
    public struct Segment: Equatable, Sendable {
        public var startTicks: Int64
        public var endTicks: Int64
        public var offset: Int64
        public var endOffset: Int64
    }

    public enum AudioCodec: Equatable, Sendable { case aac, ac3, eac3 }

    public let header: MatroskaHeader
    public let segments: [Segment]
    public let videoTrack: MatroskaTrack
    public let audioTrack: MatroskaTrack?
    public let videoEntry: FMP4SampleEntry
    public let audioEntry: FMP4SampleEntry?
    public let audioCodec: AudioCodec?
    public let audioTimescale: UInt32
    public let aacFrameSamples: UInt32
    public let codecs: String
    public let resolution: (Int, Int)
    let source: ByteSource

    public static let videoTimescale: UInt32 = 90_000
    static let minSegmentSeconds = 4.0

    init(source: ByteSource, header: MatroskaHeader, segments: [Segment], videoTrack: MatroskaTrack, audioTrack: MatroskaTrack?,
         videoEntry: FMP4SampleEntry, audioEntry: FMP4SampleEntry?, audioCodec: AudioCodec?, audioTimescale: UInt32, codecs: String) {
        self.source = source
        self.header = header
        self.segments = segments
        self.videoTrack = videoTrack
        self.audioTrack = audioTrack
        self.videoEntry = videoEntry
        self.audioEntry = audioEntry
        self.audioCodec = audioCodec
        self.audioTimescale = audioTimescale
        self.aacFrameSamples = 1024
        self.codecs = codecs
        self.resolution = (videoTrack.width, videoTrack.height)
    }

    // MARK: Preparing

    public static func isCandidate(fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return ext == "mkv"
    }

    public static func prepare(source: ByteSource) async throws -> HLSRemuxer {
        // 1. Header: grow the read until the track list is complete.
        var want = 512 * 1024
        var header: MatroskaHeader?
        for _ in 0..<6 {
            let head = try await source.read(offset: 0, length: Int(min(Int64(want), source.length)))
            do {
                header = try MatroskaHeader.parse(head)
                break
            } catch MatroskaError.needMore(let n) {
                guard Int64(head.count) < source.length else { throw MatroskaError.truncated }
                want = max(n, want * 2)
            }
        }
        guard let header, let firstCluster = header.firstClusterOffset else { throw MatroskaError.unsupported("no clusters") }

        // 2. Tracks.
        guard let video = header.tracks.first(where: { $0.kind == .video }) else { throw MatroskaError.unsupported("no video track") }
        guard !video.hasContentEncoding else { throw MatroskaError.unsupported("compressed track headers") }
        let videoEntry: FMP4SampleEntry
        let videoCodec: String
        switch video.codecID {
        case "V_MPEG4/ISO/AVC":
            guard let c = CodecString.avc(video.codecPrivate) else { throw MatroskaError.unsupported("bad avcC") }
            videoEntry = .avc(avcC: video.codecPrivate, width: video.width, height: video.height)
            videoCodec = c
        case "V_MPEGH/ISO/HEVC":
            guard let c = CodecString.hevc(video.codecPrivate) else { throw MatroskaError.unsupported("bad hvcC") }
            videoEntry = .hevc(hvcC: video.codecPrivate, width: video.width, height: video.height)
            videoCodec = c
        default:
            throw MatroskaError.unsupported("video codec \(video.codecID)")
        }
        let audioTracks = header.tracks.filter { $0.kind == .audio }
        func supported(_ t: MatroskaTrack) -> Bool {
            !t.hasContentEncoding && (t.codecID.hasPrefix("A_AAC") || t.codecID == "A_AC3" || t.codecID == "A_EAC3")
        }
        let audio = audioTracks.first(where: { supported($0) && $0.isDefault }) ?? audioTracks.first(where: supported)
        if !audioTracks.isEmpty && audio == nil { throw MatroskaError.unsupported("audio codec \(audioTracks[0].codecID)") }

        // 3. Cue index.
        guard let cuesOffset = header.cuesOffset else { throw MatroskaError.unsupported("no cue index") }
        let cueHead = try await source.read(offset: cuesOffset, length: 16)
        var hr = EBMLReader([UInt8](cueHead))
        let ch = try hr.readHeader()
        guard ch.id == EBMLID.cues, let cueSize = ch.size else { throw MatroskaError.unsupported("cue index not found") }
        let cueData = try await source.read(offset: cuesOffset, length: ch.dataStart + cueSize)
        let cues = try header.parseCues(cueData, track: video.number)
        guard !cues.isEmpty else { throw MatroskaError.unsupported("empty cue index") }

        // 4. Segments of at least a few seconds, cut at cue points (keyframes).
        let durationTicks = Int64(header.duration.rounded(.up))
        let fileEnd = min(header.segmentEnd ?? source.length, source.length)
        var bounds: [MatroskaCue] = [MatroskaCue(time: cues[0].time, clusterOffset: firstCluster)]
        for c in cues.dropFirst() where c.clusterOffset > bounds.last!.clusterOffset {
            if header.seconds(ticks: c.time - bounds.last!.time) >= minSegmentSeconds { bounds.append(c) }
        }
        // Avoid a tiny last segment.
        if bounds.count > 1, header.seconds(ticks: durationTicks - bounds.last!.time) < 1.0 { bounds.removeLast() }
        var segments: [Segment] = []
        for (i, b) in bounds.enumerated() {
            let next = i + 1 < bounds.count ? bounds[i + 1] : nil
            segments.append(Segment(startTicks: b.time, endTicks: next?.time ?? max(durationTicks, b.time + 1),
                                    offset: b.clusterOffset, endOffset: next?.clusterOffset ?? fileEnd))
        }

        // 5. Audio configuration (AC-3 family needs a real frame).
        var audioEntry: FMP4SampleEntry?
        var audioCodec: AudioCodec?
        var audioTimescale: UInt32 = 48000
        var audioCodecString: String?
        if let a = audio {
            if a.codecID.hasPrefix("A_AAC") {
                let asc = a.codecPrivate.count >= 2 ? a.codecPrivate : AudioConfig.makeASC(sampleRate: Int(a.sampleRate), channels: a.channels)
                guard let p = AudioConfig.parseASC(asc) else { throw MatroskaError.unsupported("bad AAC config") }
                audioEntry = .aac(config: asc, sampleRate: p.sampleRate, channels: max(1, p.channels == 0 ? a.channels : p.channels))
                audioCodec = .aac
                audioTimescale = UInt32(p.sampleRate)
                audioCodecString = "mp4a.40.\(p.objectType)"
            } else {
                guard let frame = try await firstFrame(source: source, track: a.number, from: firstCluster, limit: fileEnd) else {
                    throw MatroskaError.unsupported("no audio frames")
                }
                if a.codecID == "A_AC3", let info = AudioConfig.ac3(frame) {
                    audioEntry = .ac3(dac3: info.box, sampleRate: info.sampleRate, channels: info.channels)
                    audioCodec = .ac3
                    audioTimescale = UInt32(info.sampleRate)
                    audioCodecString = "ac-3"
                } else if a.codecID == "A_EAC3", let info = AudioConfig.eac3(frame) {
                    audioEntry = .eac3(dec3: info.box, sampleRate: info.sampleRate, channels: info.channels)
                    audioCodec = .eac3
                    audioTimescale = UInt32(info.sampleRate)
                    audioCodecString = "ec-3"
                } else {
                    throw MatroskaError.unsupported("unreadable \(a.codecID) stream")
                }
            }
        }
        let codecs = ([videoCodec] + (audioCodecString.map { [$0] } ?? [])).joined(separator: ",")
        return HLSRemuxer(source: source, header: header, segments: segments, videoTrack: video, audioTrack: audio,
                          videoEntry: videoEntry, audioEntry: audioEntry, audioCodec: audioCodec,
                          audioTimescale: audioTimescale, codecs: codecs)
    }

    static func readCluster(source: ByteSource, at offset: Int64, maxBytes: Int = 64 * 1024 * 1024) async throws -> Data {
        let head = try await source.read(offset: offset, length: 16)
        var r = EBMLReader([UInt8](head))
        let h = try r.readHeader()
        guard h.id == EBMLID.cluster else { throw MatroskaError.unsupported("expected a cluster") }
        let total = h.size.map { h.dataStart + $0 } ?? maxBytes
        return try await source.read(offset: offset, length: min(total, maxBytes))
    }

    static func firstFrame(source: ByteSource, track: Int, from offset: Int64, limit: Int64) async throws -> Data? {
        var pos = offset
        for _ in 0..<8 where pos < limit {
            let data = try await readCluster(source: source, at: pos)
            if let f = try MatroskaClusters.frames(in: data, allowPartial: true).first(where: { $0.track == track }) { return f.data }
            pos += Int64(data.count)
        }
        return nil
    }

    // MARK: Playlists

    public var durationSeconds: Double { header.durationSeconds }

    public func masterPlaylist() -> String {
        let bandwidth = max(1_000_000, Int(Double(source.length) * 8 / max(1, durationSeconds) * 1.3))
        var s = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n"
        var audioAttr = ""
        if audioEntry != nil {
            let lang = audioTrack?.language ?? "und"
            s += "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"\(lang)\",LANGUAGE=\"\(lang)\",DEFAULT=YES,AUTOSELECT=YES,URI=\"audio.m3u8\"\n"
            audioAttr = ",AUDIO=\"aud\""
        }
        var res = ""
        if resolution.0 > 0 && resolution.1 > 0 { res = ",RESOLUTION=\(resolution.0)x\(resolution.1)" }
        s += "#EXT-X-STREAM-INF:BANDWIDTH=\(bandwidth),CODECS=\"\(codecs)\"\(res)\(audioAttr)\n"
        s += "video.m3u8\n"
        return s
    }

    public func mediaPlaylist(video: Bool) -> String {
        let durations = segments.map { header.seconds(ticks: $0.endTicks - $0.startTicks) }
        let target = Int((durations.max() ?? 6).rounded(.up))
        var s = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(target)\n#EXT-X-MEDIA-SEQUENCE:0\n"
        s += "#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-INDEPENDENT-SEGMENTS\n"
        s += "#EXT-X-MAP:URI=\"\(video ? "init-v.mp4" : "init-a.mp4")\"\n"
        for (i, d) in durations.enumerated() {
            s += String(format: "#EXTINF:%.5f,\n", d)
            s += "\(video ? "v" : "a")\(i).m4s\n"
        }
        s += "#EXT-X-ENDLIST\n"
        return s
    }

    public func initSegment(video: Bool) -> Data? {
        if video { return FMP4.initSegment(entry: videoEntry, timescale: Self.videoTimescale) }
        guard let a = audioEntry else { return nil }
        return FMP4.initSegment(entry: a, timescale: audioTimescale)
    }

    // MARK: Segments

    func to90k(_ ticks: Int64) -> Int64 {
        // ticks * TimecodeScale ns -> 90 kHz
        let ns = Double(ticks) * Double(header.timecodeScale)
        return Int64((ns * 9 / 100_000).rounded())
    }

    /// Bytes for a segment: its clusters, read in one go.
    func clusterBytes(_ seg: Segment) async throws -> Data {
        try await source.read(offset: seg.offset, length: Int(seg.endOffset - seg.offset))
    }

    public func videoSegment(_ index: Int) async throws -> Data {
        guard segments.indices.contains(index) else { throw MatroskaError.unsupported("no such segment") }
        let seg = segments[index]
        let frames = try MatroskaClusters.frames(in: try await clusterBytes(seg), allowPartial: true)
        var video = frames.filter { $0.track == videoTrack.number }
        // Start at the keyframe that opens this segment.
        if let k = video.firstIndex(where: { $0.keyframe && $0.time >= seg.startTicks }) ?? video.firstIndex(where: { $0.keyframe }) {
            video.removeFirst(k)
        }
        // Frames before the next segment's keyframe can spill into the next cluster.
        if index + 1 < segments.count {
            let next = segments[index + 1]
            video += try await leadingFrames(at: next.offset, until: next.startTicks)
        }
        guard !video.isEmpty else { return FMP4.mediaSegment(sequence: UInt32(index + 1), baseDecodeTime: UInt64(max(0, to90k(seg.startTicks))), samples: [], video: true) }

        let pts = video.map { to90k($0.time) }
        let dts = pts.sorted()
        let segEnd = to90k(seg.endTicks)
        let fallback = Int64(Double(videoTrack.defaultDurationNs ?? 41_708_333) * 9 / 100_000)
        var samples: [FMP4Sample] = []
        samples.reserveCapacity(video.count)
        for i in video.indices {
            var duration = i + 1 < dts.count ? dts[i + 1] - dts[i] : segEnd - dts[i]
            if duration <= 0 { duration = fallback }
            samples.append(FMP4Sample(duration: UInt32(clamping: duration), compositionOffset: Int32(clamping: pts[i] - dts[i]),
                                      isSync: video[i].keyframe, data: video[i].data))
        }
        return FMP4.mediaSegment(sequence: UInt32(index + 1), baseDecodeTime: UInt64(max(0, dts[0])), samples: samples, video: true)
    }

    /// Video frames at the start of the cluster at `offset` that come before the keyframe at `until`.
    func leadingFrames(at offset: Int64, until: Int64) async throws -> [MatroskaFrame] {
        // Usually the cluster opens with that keyframe, so a small peek settles it.
        let peek = try await source.read(offset: offset, length: 256 * 1024)
        var frames = try MatroskaClusters.frames(in: peek, allowPartial: true).filter { $0.track == videoTrack.number }
        if let first = frames.first, first.keyframe, first.time >= until { return [] }
        if !frames.contains(where: { $0.keyframe && $0.time >= until }) {
            frames = try MatroskaClusters.frames(in: try await Self.readCluster(source: source, at: offset), allowPartial: true)
                .filter { $0.track == videoTrack.number }
        }
        guard let stop = frames.firstIndex(where: { $0.keyframe && $0.time >= until }) else { return [] }
        return Array(frames[..<stop])
    }

    public func audioSegment(_ index: Int) async throws -> Data {
        guard let audioTrack, let codec = audioCodec, segments.indices.contains(index) else { throw MatroskaError.unsupported("no audio") }
        let seg = segments[index]
        let frames = try MatroskaClusters.frames(in: try await clusterBytes(seg), allowPartial: true).filter { $0.track == audioTrack.number }
        let rate = Double(audioTimescale)
        let start = frames.first.map { header.seconds(ticks: $0.time) } ?? header.seconds(ticks: seg.startTicks)
        let base = UInt64(max(0, (start * rate).rounded()))
        let samples = frames.map { f -> FMP4Sample in
            FMP4Sample(duration: frameSamples(f.data, codec: codec), compositionOffset: 0, isSync: true, data: f.data)
        }
        return FMP4.mediaSegment(sequence: UInt32(index + 1), baseDecodeTime: base, samples: samples, video: false)
    }

    func frameSamples(_ data: Data, codec: AudioCodec) -> UInt32 {
        switch codec {
        case .aac:
            return aacFrameSamples
        case .ac3:
            return UInt32(1536 * max(1, Self.syncFrames(data, eac3: false)))
        case .eac3:
            let n = Self.syncFrames(data, eac3: true)
            return UInt32(n > 0 ? n : 1536)
        }
    }

    /// AC-3: number of sync frames. E-AC-3: total samples across independent sync frames.
    static func syncFrames(_ data: Data, eac3: Bool) -> Int {
        let b = [UInt8](data)
        var pos = 0
        var count = 0
        while pos + 6 <= b.count, b[pos] == 0x0B, b[pos + 1] == 0x77 {
            if eac3 {
                let strmtyp = b[pos + 2] >> 6
                let frmsiz = (Int(b[pos + 2] & 0x07) << 8) | Int(b[pos + 3])
                let fscod = b[pos + 4] >> 6
                let numblks = fscod == 3 ? 6 : [1, 2, 3, 6][Int((b[pos + 4] >> 4) & 0x03)]
                if strmtyp != 1 { count += numblks * 256 }
                pos += (frmsiz + 1) * 2
            } else {
                let fscod = Int(b[pos + 4] >> 6)
                let frmsizecod = Int(b[pos + 4] & 0x3F)
                guard fscod < 3, frmsizecod < 38 else { break }
                pos += ac3FrameWords[frmsizecod][fscod] * 2
                count += 1
            }
        }
        return count
    }

    static let ac3FrameWords: [[Int]] = [
        [64, 69, 96], [64, 70, 96], [80, 87, 120], [80, 88, 120], [96, 104, 144], [96, 105, 144],
        [112, 121, 168], [112, 122, 168], [128, 139, 192], [128, 140, 192], [160, 174, 240], [160, 175, 240],
        [192, 208, 288], [192, 209, 288], [224, 243, 336], [224, 244, 336], [256, 278, 384], [256, 279, 384],
        [320, 348, 480], [320, 349, 480], [384, 417, 576], [384, 418, 576], [448, 487, 672], [448, 488, 672],
        [512, 557, 768], [512, 558, 768], [640, 696, 960], [640, 697, 960], [768, 835, 1152], [768, 836, 1152],
        [896, 975, 1344], [896, 976, 1344], [1024, 1114, 1536], [1024, 1115, 1536], [1152, 1253, 1728],
        [1152, 1254, 1728], [1280, 1393, 1920], [1280, 1394, 1920],
    ]
}
