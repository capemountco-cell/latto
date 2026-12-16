import Foundation

/// Builds fragmented MP4 (CMAF-style) init and media segments for HLS.
struct BoxWriter {
    var bytes: [UInt8] = []

    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: UInt16) { bytes += [UInt8(v >> 8), UInt8(v & 0xFF)] }
    mutating func u24(_ v: UInt32) { bytes += [UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
    mutating func u32(_ v: UInt32) { bytes += [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)] }
    mutating func i32(_ v: Int32) { u32(UInt32(bitPattern: v)) }
    mutating func u64(_ v: UInt64) { u32(UInt32(v >> 32)); u32(UInt32(v & 0xFFFF_FFFF)) }
    mutating func fourcc(_ s: String) { bytes += Array(s.utf8.prefix(4)) }
    mutating func zeros(_ n: Int) { bytes += [UInt8](repeating: 0, count: n) }
    mutating func append(_ b: [UInt8]) { bytes += b }

    static func box(_ type: String, _ body: (inout BoxWriter) -> Void) -> [UInt8] {
        var w = BoxWriter()
        body(&w)
        var out = BoxWriter()
        out.u32(UInt32(8 + w.bytes.count))
        out.fourcc(type)
        out.append(w.bytes)
        return out.bytes
    }

    static func fullBox(_ type: String, version: UInt8, flags: UInt32, _ body: (inout BoxWriter) -> Void) -> [UInt8] {
        box(type) { w in
            w.u8(version)
            w.u24(flags)
            body(&w)
        }
    }
}

/// What an init segment needs to describe one track.
public enum FMP4SampleEntry: Equatable, Sendable {
    case avc(avcC: [UInt8], width: Int, height: Int)
    case hevc(hvcC: [UInt8], width: Int, height: Int)
    case aac(config: [UInt8], sampleRate: Int, channels: Int)
    case ac3(dac3: [UInt8], sampleRate: Int, channels: Int)
    case eac3(dec3: [UInt8], sampleRate: Int, channels: Int)

    var isVideo: Bool {
        switch self {
        case .avc, .hevc: return true
        default: return false
        }
    }
}

public struct FMP4Sample: Equatable, Sendable {
    public var duration: UInt32
    public var compositionOffset: Int32
    public var isSync: Bool
    public var data: Data
}

public enum FMP4 {
    public static let trackID: UInt32 = 1

    public static func initSegment(entry: FMP4SampleEntry, timescale: UInt32) -> Data {
        let ftyp = BoxWriter.box("ftyp") { w in
            w.fourcc("iso6"); w.u32(0)
            for b in ["iso6", "cmfc", "iso5", "dash", "mp41"] { w.fourcc(b) }
        }
        let mvhd = BoxWriter.fullBox("mvhd", version: 0, flags: 0) { w in
            w.u32(0); w.u32(0)          // creation, modification
            w.u32(1000); w.u32(0)       // timescale, duration
            w.u32(0x0001_0000)          // rate 1.0
            w.u16(0x0100); w.zeros(10)  // volume, reserved
            matrix(&w)
            w.zeros(24)                 // pre_defined
            w.u32(trackID + 1)          // next track id
        }
        let (width, height): (Int, Int) = {
            switch entry {
            case .avc(_, let w, let h), .hevc(_, let w, let h): return (w, h)
            default: return (0, 0)
            }
        }()
        let tkhd = BoxWriter.fullBox("tkhd", version: 0, flags: 0x7) { w in
            w.u32(0); w.u32(0)
            w.u32(trackID); w.u32(0)
            w.u32(0)                    // duration
            w.zeros(8)
            w.u16(0); w.u16(0)          // layer, alternate group
            w.u16(entry.isVideo ? 0 : 0x0100)
            w.u16(0)
            matrix(&w)
            w.u32(UInt32(width) << 16)
            w.u32(UInt32(height) << 16)
        }
        let mdhd = BoxWriter.fullBox("mdhd", version: 0, flags: 0) { w in
            w.u32(0); w.u32(0)
            w.u32(timescale); w.u32(0)
            w.u16(0x55C4)               // "und"
            w.u16(0)
        }
        let hdlr = BoxWriter.fullBox("hdlr", version: 0, flags: 0) { w in
            w.u32(0)
            w.fourcc(entry.isVideo ? "vide" : "soun")
            w.zeros(12)
            w.append(Array((entry.isVideo ? "VideoHandler" : "SoundHandler").utf8)); w.u8(0)
        }
        let mediaHeader = entry.isVideo
            ? BoxWriter.fullBox("vmhd", version: 0, flags: 1) { w in w.zeros(8) }
            : BoxWriter.fullBox("smhd", version: 0, flags: 0) { w in w.zeros(4) }
        let dinf = BoxWriter.box("dinf") { w in
            w.append(BoxWriter.fullBox("dref", version: 0, flags: 0) { d in
                d.u32(1)
                d.append(BoxWriter.fullBox("url ", version: 0, flags: 1) { _ in })
            })
        }
        let stsd = BoxWriter.fullBox("stsd", version: 0, flags: 0) { w in
            w.u32(1)
            w.append(sampleEntry(entry))
        }
        let emptyTables = ["stts", "stsc", "stco"].map { t in BoxWriter.fullBox(t, version: 0, flags: 0) { w in w.u32(0) } }
        let stsz = BoxWriter.fullBox("stsz", version: 0, flags: 0) { w in w.u32(0); w.u32(0) }
        let stbl = BoxWriter.box("stbl") { w in
            w.append(stsd)
            w.append(emptyTables[0]); w.append(emptyTables[1]); w.append(stsz); w.append(emptyTables[2])
        }
        let minf = BoxWriter.box("minf") { w in w.append(mediaHeader); w.append(dinf); w.append(stbl) }
        let mdia = BoxWriter.box("mdia") { w in w.append(mdhd); w.append(hdlr); w.append(minf) }
        let trak = BoxWriter.box("trak") { w in w.append(tkhd); w.append(mdia) }
        let mvex = BoxWriter.box("mvex") { w in
            w.append(BoxWriter.fullBox("trex", version: 0, flags: 0) { t in
                t.u32(trackID); t.u32(1); t.u32(0); t.u32(0); t.u32(0)
            })
        }
        let moov = BoxWriter.box("moov") { w in w.append(mvhd); w.append(trak); w.append(mvex) }
        return Data(ftyp + moov)
    }

    static func matrix(_ w: inout BoxWriter) {
        for v: UInt32 in [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000] { w.u32(v) }
    }

    static func sampleEntry(_ entry: FMP4SampleEntry) -> [UInt8] {
        switch entry {
        case .avc(let config, let width, let height):
            return visualEntry("avc1", width: width, height: height, config: BoxWriter.box("avcC") { $0.append(config) })
        case .hevc(let config, let width, let height):
            return visualEntry("hvc1", width: width, height: height, config: BoxWriter.box("hvcC") { $0.append(config) })
        case .aac(let config, let rate, let channels):
            return audioEntry("mp4a", sampleRate: rate, channels: channels, config: esds(config))
        case .ac3(let dac3, let rate, let channels):
            return audioEntry("ac-3", sampleRate: rate, channels: channels, config: BoxWriter.box("dac3") { $0.append(dac3) })
        case .eac3(let dec3, let rate, let channels):
            return audioEntry("ec-3", sampleRate: rate, channels: channels, config: BoxWriter.box("dec3") { $0.append(dec3) })
        }
    }

    static func visualEntry(_ type: String, width: Int, height: Int, config: [UInt8]) -> [UInt8] {
        BoxWriter.box(type) { w in
            w.zeros(6); w.u16(1)
            w.zeros(16)
            w.u16(UInt16(clamping: width)); w.u16(UInt16(clamping: height))
            w.u32(0x0048_0000); w.u32(0x0048_0000)
            w.u32(0)
            w.u16(1)
            w.zeros(32)
            w.u16(0x0018)
            w.u16(0xFFFF)
            w.append(config)
        }
    }

    static func audioEntry(_ type: String, sampleRate: Int, channels: Int, config: [UInt8]) -> [UInt8] {
        BoxWriter.box(type) { w in
            w.zeros(6); w.u16(1)
            w.zeros(8)
            w.u16(UInt16(clamping: channels)); w.u16(16)
            w.u16(0); w.u16(0)
            w.u32(UInt32(min(sampleRate, 65535)) << 16)
            w.append(config)
        }
    }

    static func esds(_ asc: [UInt8]) -> [UInt8] {
        func descriptor(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
            // Four-byte length form, as most muxers write it.
            let n = body.count
            return [tag, UInt8(0x80 | ((n >> 21) & 0x7F)), UInt8(0x80 | ((n >> 14) & 0x7F)), UInt8(0x80 | ((n >> 7) & 0x7F)), UInt8(n & 0x7F)] + body
        }
        let dsi = descriptor(0x05, asc)
        var dcd: [UInt8] = [0x40, 0x15, 0, 0, 0]
        dcd += [0, 0x02, 0xEE, 0x00]    // max bitrate (192 kbps; informative)
        dcd += [0, 0x02, 0xEE, 0x00]    // average bitrate
        let decoderConfig = descriptor(0x04, dcd + dsi)
        let sl = descriptor(0x06, [0x02])
        let es = descriptor(0x03, [0x00, 0x01, 0x00] + decoderConfig + sl)
        return BoxWriter.fullBox("esds", version: 0, flags: 0) { $0.append(es) }
    }

    /// One moof+mdat fragment.
    public static func mediaSegment(sequence: UInt32, baseDecodeTime: UInt64, samples: [FMP4Sample], video: Bool) -> Data {
        // trun flags: data offset, duration, size, (video) flags and composition offsets.
        let trunFlags: UInt32 = video ? 0x000F01 : 0x000301
        func moof(dataOffset: Int32) -> [UInt8] {
            let mfhd = BoxWriter.fullBox("mfhd", version: 0, flags: 0) { $0.u32(sequence) }
            let tfhd = BoxWriter.fullBox("tfhd", version: 0, flags: 0x020000) { $0.u32(trackID) }
            let tfdt = BoxWriter.fullBox("tfdt", version: 1, flags: 0) { $0.u64(baseDecodeTime) }
            let trun = BoxWriter.fullBox("trun", version: video ? 1 : 0, flags: trunFlags) { w in
                w.u32(UInt32(samples.count))
                w.i32(dataOffset)
                for s in samples {
                    w.u32(s.duration)
                    w.u32(UInt32(s.data.count))
                    if video {
                        w.u32(s.isSync ? 0x0200_0000 : 0x0101_0000)
                        w.i32(s.compositionOffset)
                    }
                }
            }
            let traf = BoxWriter.box("traf") { w in w.append(tfhd); w.append(tfdt); w.append(trun) }
            return BoxWriter.box("moof") { w in w.append(mfhd); w.append(traf) }
        }
        let size = moof(dataOffset: 0).count
        let header = moof(dataOffset: Int32(size + 8))
        let payload = samples.reduce(0) { $0 + $1.data.count }
        var mdatHeader = BoxWriter()
        mdatHeader.u32(UInt32(8 + payload))
        mdatHeader.fourcc("mdat")
        var out = Data(capacity: header.count + 8 + payload)
        out.append(contentsOf: header)
        out.append(contentsOf: mdatHeader.bytes)
        for s in samples { out.append(s.data) }
        return out
    }
}

/// Bit reader for codec headers.
struct BitReader {
    let bytes: [UInt8]
    var bit = 0
    init(_ bytes: [UInt8]) { self.bytes = bytes }
    var remaining: Int { bytes.count * 8 - bit }
    mutating func read(_ n: Int) -> UInt32 {
        var v: UInt32 = 0
        for _ in 0..<n {
            let byte = bit >> 3
            let b: UInt32 = byte < bytes.count ? UInt32((bytes[byte] >> (7 - UInt8(bit & 7))) & 1) : 0
            v = (v << 1) | b
            bit += 1
        }
        return v
    }
}

struct BitWriter {
    var bytes: [UInt8] = []
    var bit = 0
    mutating func write(_ v: UInt32, _ n: Int) {
        for i in stride(from: n - 1, through: 0, by: -1) {
            if bit % 8 == 0 { bytes.append(0) }
            if (v >> UInt32(i)) & 1 == 1 { bytes[bytes.count - 1] |= UInt8(0x80 >> (bit % 8)) }
            bit += 1
        }
    }
}

/// Codec configuration helpers for the audio formats AVPlayer accepts in HLS.
public enum AudioConfig {
    static let aacRates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

    /// Parses an AudioSpecificConfig: object type, core sample rate, channels.
    public static func parseASC(_ asc: [UInt8]) -> (objectType: Int, sampleRate: Int, channels: Int)? {
        guard asc.count >= 2 else { return nil }
        var r = BitReader(asc)
        var aot = Int(r.read(5))
        if aot == 31 { aot = 32 + Int(r.read(6)) }
        let idx = Int(r.read(4))
        let rate = idx == 15 ? Int(r.read(24)) : (idx < aacRates.count ? aacRates[idx] : 0)
        let ch = Int(r.read(4))
        guard rate > 0 else { return nil }
        return (aot, rate, ch)
    }

    /// AudioSpecificConfig for AAC-LC when the file carries none.
    public static func makeASC(sampleRate: Int, channels: Int) -> [UInt8] {
        let idx = aacRates.firstIndex(of: sampleRate) ?? 3
        var w = BitWriter()
        w.write(2, 5)
        w.write(UInt32(idx), 4)
        w.write(UInt32(min(channels, 7)), 4)
        w.write(0, 3)
        return w.bytes
    }

    static let acmodChannels = [2, 1, 2, 3, 3, 4, 4, 5]

    public struct AC3Info: Equatable {
        public var sampleRate: Int
        public var channels: Int
        public var samplesPerFrame: Int
        public var box: [UInt8]
    }

    /// Builds a dac3 box body from an AC-3 sync frame.
    public static func ac3(_ frame: Data) -> AC3Info? {
        let b = [UInt8](frame.prefix(16))
        guard b.count >= 8, b[0] == 0x0B, b[1] == 0x77 else { return nil }
        var r = BitReader(b)
        _ = r.read(16); _ = r.read(16)
        let fscod = Int(r.read(2))
        let frmsizecod = Int(r.read(6))
        let bsid = r.read(5)
        let bsmod = r.read(3)
        let acmod = Int(r.read(3))
        if (acmod & 1) != 0 && acmod != 1 { _ = r.read(2) }
        if (acmod & 4) != 0 { _ = r.read(2) }
        if acmod == 2 { _ = r.read(2) }
        let lfeon = r.read(1)
        guard fscod < 3, bsid <= 10 else { return nil }
        let rate = [48000, 44100, 32000][fscod]
        var w = BitWriter()
        w.write(UInt32(fscod), 2); w.write(bsid, 5); w.write(bsmod, 3); w.write(UInt32(acmod), 3)
        w.write(lfeon, 1); w.write(UInt32(frmsizecod >> 1), 5); w.write(0, 5)
        return AC3Info(sampleRate: rate, channels: acmodChannels[acmod] + Int(lfeon), samplesPerFrame: 1536, box: w.bytes)
    }

    /// Builds a dec3 box body from an E-AC-3 sync frame (single independent substream).
    public static func eac3(_ frame: Data) -> AC3Info? {
        let b = [UInt8](frame.prefix(16))
        guard b.count >= 8, b[0] == 0x0B, b[1] == 0x77 else { return nil }
        var r = BitReader(b)
        _ = r.read(16)
        _ = r.read(2)                    // strmtyp
        _ = r.read(3)                    // substreamid
        let frmsiz = Int(r.read(11))
        let fscod = Int(r.read(2))
        var numblks = 6
        var rate: Int
        if fscod == 3 {
            let fscod2 = Int(r.read(2))
            guard fscod2 < 3 else { return nil }
            rate = [24000, 22050, 16000][fscod2]
        } else {
            numblks = [1, 2, 3, 6][Int(r.read(2))]
            rate = [48000, 44100, 32000][fscod]
        }
        let acmod = Int(r.read(3))
        let lfeon = r.read(1)
        let bsid = r.read(5)
        guard bsid > 10, bsid <= 16 else { return nil }
        let frameBytes = (frmsiz + 1) * 2
        let samples = numblks * 256
        let kbps = UInt32(frameBytes * 8 * rate / samples / 1000)
        var w = BitWriter()
        w.write(kbps, 13)
        w.write(0, 3)                    // num_ind_sub - 1
        w.write(UInt32(fscod == 3 ? 0 : fscod), 2)
        w.write(bsid, 5)
        w.write(0, 1)                    // reserved
        w.write(0, 1)                    // asvc
        w.write(0, 3)                    // bsmod
        w.write(UInt32(acmod), 3)
        w.write(lfeon, 1)
        w.write(0, 3)                    // reserved
        w.write(0, 4)                    // num_dep_sub
        w.write(0, 1)                    // reserved
        return AC3Info(sampleRate: rate, channels: acmodChannels[acmod] + Int(lfeon), samplesPerFrame: samples, box: w.bytes)
    }
}

/// RFC 6381 codec strings for the HLS master playlist.
public enum CodecString {
    public static func avc(_ avcC: [UInt8]) -> String? {
        guard avcC.count >= 4 else { return nil }
        return String(format: "avc1.%02X%02X%02X", avcC[1], avcC[2], avcC[3])
    }

    public static func hevc(_ hvcC: [UInt8]) -> String? {
        guard hvcC.count >= 13 else { return nil }
        let space = Int(hvcC[1] >> 6)
        let tier = (hvcC[1] >> 5) & 1
        let profile = Int(hvcC[1] & 0x1F)
        var compat = UInt32(hvcC[2]) << 24 | UInt32(hvcC[3]) << 16 | UInt32(hvcC[4]) << 8 | UInt32(hvcC[5])
        var reversed: UInt32 = 0
        for _ in 0..<32 { reversed = (reversed << 1) | (compat & 1); compat >>= 1 }
        var constraints = Array(hvcC[6..<12])
        while let last = constraints.last, last == 0 { constraints.removeLast() }
        let level = Int(hvcC[12])
        var s = "hvc1." + (space > 0 ? String(UnicodeScalar(UInt8(64 + space))) : "") + "\(profile)"
        s += "." + String(reversed, radix: 16, uppercase: true)
        s += "." + (tier == 1 ? "H" : "L") + "\(level)"
        for c in constraints { s += "." + String(c, radix: 16, uppercase: true) }
        return s
    }
}
