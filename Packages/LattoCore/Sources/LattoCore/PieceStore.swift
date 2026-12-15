import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum PieceStoreError: Error {
    case io(String)
}

/// Stores a torrent's bytes in one sparse file laid out exactly like the
/// torrent's concatenated data, plus the info dictionary and a have-bitfield
/// so a stream can resume instantly.
public final class PieceStore: @unchecked Sendable {
    public let directory: URL
    private let fd: Int32
    public let totalLength: Int64

    public init(directory: URL, totalLength: Int64) throws {
        self.directory = directory
        self.totalLength = totalLength
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("data").path
        let f = open(path, O_RDWR | O_CREAT, 0o644)
        guard f >= 0 else { throw PieceStoreError.io("open failed: \(errno)") }
        var st = stat()
        if fstat(f, &st) == 0, Int64(st.st_size) < totalLength {
            if ftruncate(f, off_t(totalLength)) != 0 { close(f); throw PieceStoreError.io("truncate failed: \(errno)") }
        }
        fd = f
    }

    deinit { close(fd) }

    public func write(_ data: Data, at offset: Int64) throws {
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = pwrite(fd, raw.baseAddress!.advanced(by: done), raw.count - done, off_t(offset) + off_t(done))
                if n <= 0 { throw PieceStoreError.io("write failed: \(errno)") }
                done += n
            }
        }
    }

    public func read(at offset: Int64, length: Int) throws -> Data {
        var buffer = Data(count: length)
        let got = try buffer.withUnsafeMutableBytes { raw -> Int in
            var done = 0
            while done < length {
                let n = pread(fd, raw.baseAddress!.advanced(by: done), length - done, off_t(offset) + off_t(done))
                if n < 0 { throw PieceStoreError.io("read failed: \(errno)") }
                if n == 0 { break }
                done += n
            }
            return done
        }
        if got < length { buffer.count = got }
        return buffer
    }

    public func saveHave(_ bitfield: Bitfield) {
        try? bitfield.data.write(to: directory.appendingPathComponent("have"), options: .atomic)
    }

    public static func loadHave(directory: URL, count: Int) -> Bitfield? {
        guard let d = try? Data(contentsOf: directory.appendingPathComponent("have")) else { return nil }
        return Bitfield(data: d, count: count)
    }

    public static func saveInfo(_ raw: Data, directory: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? raw.write(to: directory.appendingPathComponent("info"), options: .atomic)
    }

    public static func loadInfo(directory: URL) -> Data? {
        try? Data(contentsOf: directory.appendingPathComponent("info"))
    }
}

/// Size accounting and eviction for the stream cache.
public enum CacheManager {
    public static func directorySize(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let f as URL in e {
            let v = try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
            total += Int64(v?.totalFileAllocatedSize ?? v?.fileAllocatedSize ?? 0)
        }
        return total
    }

    /// Deletes the least recently used torrent folders until the cache fits in `limit`.
    public static func evict(root: URL, limit: Int64, keep: Set<String>) {
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        var entries = dirs.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast, directorySize($0)) }
        var total = entries.reduce(Int64(0)) { $0 + $1.2 }
        entries.sort { $0.1 < $1.1 }
        for (url, _, size) in entries where total > limit {
            if keep.contains(url.lastPathComponent) { continue }
            try? FileManager.default.removeItem(at: url)
            total -= size
        }
    }
}
