import XCTest
@testable import LattoCore

final class RemuxTests: XCTestCase {
    func source(_ name: String) throws -> FileByteSource {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "mkv", subdirectory: "Fixtures"))
        return try FileByteSource(url: url)
    }

    /// Box tree walk: returns the payload (after the header) of the first box with this path.
    func box(_ data: Data, _ path: [String]) -> [UInt8]? {
        var bytes = [UInt8](data)
        for name in path {
            var pos = 0
            var found: [UInt8]?
            while pos + 8 <= bytes.count {
                let size = Int(bytes[pos]) << 24 | Int(bytes[pos + 1]) << 16 | Int(bytes[pos + 2]) << 8 | Int(bytes[pos + 3])
                let type = String(decoding: bytes[(pos + 4)..<(pos + 8)], as: UTF8.self)
                guard size >= 8, pos + size <= bytes.count else { return nil }
                if type == name { found = Array(bytes[(pos + 8)..<(pos + size)]); break }
                pos += size
            }
            guard let f = found else { return nil }
            bytes = f
        }
        return bytes
    }

    func be32(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) << 24 | Int(b[i + 1]) << 16 | Int(b[i + 2]) << 8 | Int(b[i + 3]) }

    struct Fragment { var base: Int; var count: Int; var total: Int; var syncFirst: Bool }

    func fragment(_ data: Data, video: Bool) throws -> Fragment {
        let tfdt = try XCTUnwrap(box(data, ["moof", "traf", "tfdt"]))
        let base = be32(tfdt, 4) << 32 | be32(tfdt, 8)
        let trun = try XCTUnwrap(box(data, ["moof", "traf", "trun"]))
        let count = be32(trun, 4)
        let per = video ? 16 : 8
        var total = 0
        var pos = 12
        var syncFirst = false
        for i in 0..<count {
            total += be32(trun, pos)
            if video && i == 0 { syncFirst = be32(trun, pos + 8) == 0x0200_0000 }
            pos += per
        }
        // The mdat must hold exactly the bytes the run describes.
        let mdat = try XCTUnwrap(box(data, ["mdat"]))
        var sizes = 0
        pos = 12
        for _ in 0..<count { sizes += be32(trun, pos + 4); pos += per }
        XCTAssertEqual(mdat.count, sizes)
        return Fragment(base: base, count: count, total: total, syncFirst: syncFirst)
    }

    func testH264AACRemux() async throws {
        let r = try await HLSRemuxer.prepare(source: try source("h264-aac"))
        XCTAssertTrue(r.codecs.hasPrefix("avc1.64"), r.codecs)
        XCTAssertTrue(r.codecs.hasSuffix("mp4a.40.2"), r.codecs)
        XCTAssertEqual(r.resolution.0, 320)
        XCTAssertGreaterThanOrEqual(r.segments.count, 3)
        XCTAssertEqual(r.durationSeconds, 13, accuracy: 0.2)

        var videoFrames = 0
        var audioFrames = 0
        var nextVideo: Int?
        for i in r.segments.indices {
            let v = try fragment(try await r.videoSegment(i), video: true)
            XCTAssertTrue(v.syncFirst, "segment \(i) must open on a keyframe")
            if let n = nextVideo { XCTAssertEqual(v.base, n, "video timeline must be continuous at segment \(i)") }
            nextVideo = v.base + v.total
            videoFrames += v.count
            let a = try fragment(try await r.audioSegment(i), video: false)
            audioFrames += a.count
        }
        XCTAssertEqual(videoFrames, 13 * 24)
        XCTAssertEqual(Double(audioFrames), 13 * 48000 / 1024, accuracy: 3)
        XCTAssertEqual(Double(nextVideo!) / 90000, 13, accuracy: 0.1)

        let master = r.masterPlaylist()
        XCTAssertTrue(master.contains("AUDIO=\"aud\""))
        XCTAssertTrue(r.mediaPlaylist(video: true).contains("#EXT-X-MAP:URI=\"init-v.mp4\""))
        XCTAssertNotNil(box(try XCTUnwrap(r.initSegment(video: true)), ["moov", "trak", "mdia", "minf", "stbl", "stsd"]))
        try await dumpIfAsked(r, name: "h264-aac")
    }

    func testHEVCEAC3Remux() async throws {
        let r = try await HLSRemuxer.prepare(source: try source("hevc-eac3"))
        XCTAssertTrue(r.codecs.hasPrefix("hvc1.1."), r.codecs)
        XCTAssertTrue(r.codecs.hasSuffix(",ec-3"), r.codecs)
        guard case .eac3(let dec3, let rate, let channels)? = r.audioEntry else { return XCTFail("expected E-AC-3") }
        XCTAssertEqual(rate, 48000)
        XCTAssertEqual(channels, 6)
        XCTAssertEqual(dec3.count, 5)
        var videoFrames = 0
        for i in r.segments.indices {
            let v = try fragment(try await r.videoSegment(i), video: true)
            XCTAssertTrue(v.syncFirst)
            videoFrames += v.count
            _ = try fragment(try await r.audioSegment(i), video: false)
        }
        XCTAssertEqual(videoFrames, 9 * 25)
        try await dumpIfAsked(r, name: "hevc-eac3")
    }

    func testCodecStrings() {
        XCTAssertEqual(CodecString.avc([1, 0x64, 0x00, 0x28]), "avc1.640028")
        // Main profile, level 4.0, constraint 0x90.
        let hvcC: [UInt8] = [1, 0x01, 0x60, 0, 0, 0, 0x90, 0, 0, 0, 0, 0, 120]
        XCTAssertEqual(CodecString.hevc(hvcC), "hvc1.1.6.L120.90")
    }

    func testASC() {
        let asc = AudioConfig.makeASC(sampleRate: 48000, channels: 2)
        XCTAssertEqual(asc, [0x11, 0x90])
        let p = AudioConfig.parseASC(asc)
        XCTAssertEqual(p?.objectType, 2)
        XCTAssertEqual(p?.sampleRate, 48000)
        XCTAssertEqual(p?.channels, 2)
    }

    func testRejectsUnsupportedFiles() async throws {
        struct Bytes: ByteSource {
            let data: Data
            var length: Int64 { Int64(data.count) }
            func read(offset: Int64, length: Int) async throws -> Data {
                let s = Int(offset)
                return data.subdata(in: min(s, data.count)..<min(s + length, data.count))
            }
        }
        do {
            _ = try await HLSRemuxer.prepare(source: Bytes(data: Data(repeating: 7, count: 4096)))
            XCTFail("should reject")
        } catch {}
    }

    /// LATTO_HLS_DUMP=/dir writes the whole HLS tree so ffmpeg can check it.
    func dumpIfAsked(_ r: HLSRemuxer, name: String) async throws {
        guard let dir = ProcessInfo.processInfo.environment["LATTO_HLS_DUMP"] else { return }
        let base = URL(fileURLWithPath: dir).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try r.masterPlaylist().write(to: base.appendingPathComponent("master.m3u8"), atomically: true, encoding: .utf8)
        try r.mediaPlaylist(video: true).write(to: base.appendingPathComponent("video.m3u8"), atomically: true, encoding: .utf8)
        try r.mediaPlaylist(video: false).write(to: base.appendingPathComponent("audio.m3u8"), atomically: true, encoding: .utf8)
        try r.initSegment(video: true)!.write(to: base.appendingPathComponent("init-v.mp4"))
        try r.initSegment(video: false)?.write(to: base.appendingPathComponent("init-a.mp4"))
        for i in r.segments.indices {
            try await r.videoSegment(i).write(to: base.appendingPathComponent("v\(i).m4s"))
            try await r.audioSegment(i).write(to: base.appendingPathComponent("a\(i).m4s"))
        }
    }
}
