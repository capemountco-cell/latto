import Foundation

public enum BencodeError: Error, Equatable {
    case unexpectedEnd
    case invalidFormat(String)
    case tooDeep
}

/// A bencoded value (BEP 3). Dictionary keys are decoded as UTF-8 strings,
/// which is what every key used by the BitTorrent protocol is in practice.
public indirect enum BValue: Equatable, Sendable {
    case int(Int64)
    case bytes(Data)
    case list([BValue])
    case dict([String: BValue])

    public subscript(key: String) -> BValue? {
        if case .dict(let d) = self { return d[key] }
        return nil
    }

    public var int: Int64? { if case .int(let v) = self { return v }; return nil }
    public var data: Data? { if case .bytes(let v) = self { return v }; return nil }
    public var list: [BValue]? { if case .list(let v) = self { return v }; return nil }
    public var dict: [String: BValue]? { if case .dict(let v) = self { return v }; return nil }
    public var string: String? {
        guard let d = data else { return nil }
        return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1)
    }

    public static func string(_ s: String) -> BValue { .bytes(Data(s.utf8)) }
}

public struct BDecoder {
    private let bytes: [UInt8]
    private(set) var position: Int = 0
    /// Byte ranges of the values of the top-level dictionary, keyed by key.
    /// Used to hash the raw `info` dictionary exactly as it appears on the wire.
    public private(set) var topLevelSpans: [String: Range<Int>] = [:]

    public init(_ data: Data) { self.bytes = [UInt8](data) }
    public init(bytes: [UInt8]) { self.bytes = bytes }

    /// Decodes one complete value; trailing bytes are an error.
    public static func decode(_ data: Data) throws -> BValue {
        var d = BDecoder(data)
        let v = try d.decodeValue(depth: 0)
        guard d.position == d.bytes.count else { throw BencodeError.invalidFormat("trailing bytes") }
        return v
    }

    /// Decodes one value from the start of `data` and reports how many bytes it used.
    public static func decodePrefix(_ data: Data) throws -> (BValue, Int) {
        var d = BDecoder(data)
        let v = try d.decodeValue(depth: 0)
        return (v, d.position)
    }

    public mutating func decodeRoot() throws -> BValue {
        try decodeValue(depth: 0)
    }

    private func peek() throws -> UInt8 {
        guard position < bytes.count else { throw BencodeError.unexpectedEnd }
        return bytes[position]
    }

    mutating func decodeValue(depth: Int) throws -> BValue {
        guard depth < 64 else { throw BencodeError.tooDeep }
        let c = try peek()
        switch c {
        case UInt8(ascii: "i"):
            position += 1
            return .int(try readInt(until: UInt8(ascii: "e")))
        case UInt8(ascii: "l"):
            position += 1
            var items: [BValue] = []
            while try peek() != UInt8(ascii: "e") {
                items.append(try decodeValue(depth: depth + 1))
            }
            position += 1
            return .list(items)
        case UInt8(ascii: "d"):
            position += 1
            var dict: [String: BValue] = [:]
            while try peek() != UInt8(ascii: "e") {
                let keyData = try readBytes()
                let key = String(decoding: keyData, as: UTF8.self)
                let start = position
                let value = try decodeValue(depth: depth + 1)
                if depth == 0 { topLevelSpans[key] = start..<position }
                dict[key] = value
            }
            position += 1
            return .dict(dict)
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            return .bytes(Data(try readBytes()))
        default:
            throw BencodeError.invalidFormat("unexpected byte \(c) at \(position)")
        }
    }

    private mutating func readInt(until terminator: UInt8) throws -> Int64 {
        var negative = false
        var value: Int64 = 0
        var digits = 0
        if try peek() == UInt8(ascii: "-") { negative = true; position += 1 }
        while true {
            let c = try peek()
            position += 1
            if c == terminator { break }
            guard c >= 48 && c <= 57 else { throw BencodeError.invalidFormat("bad integer digit") }
            let (m, o1) = value.multipliedReportingOverflow(by: 10)
            let (a, o2) = m.addingReportingOverflow(Int64(c - 48))
            guard !o1 && !o2 else { throw BencodeError.invalidFormat("integer overflow") }
            value = a
            digits += 1
        }
        guard digits > 0 else { throw BencodeError.invalidFormat("empty integer") }
        return negative ? -value : value
    }

    private mutating func readBytes() throws -> ArraySlice<UInt8> {
        let length = try readInt(until: UInt8(ascii: ":"))
        guard length >= 0, length <= Int64(bytes.count - position) else { throw BencodeError.unexpectedEnd }
        let start = position
        position += Int(length)
        return bytes[start..<position]
    }
}

public enum BEncoder {
    public static func encode(_ value: BValue) -> Data {
        var out = Data()
        append(value, to: &out)
        return out
    }

    private static func append(_ value: BValue, to out: inout Data) {
        switch value {
        case .int(let v):
            out.append(contentsOf: Array("i\(v)e".utf8))
        case .bytes(let d):
            out.append(contentsOf: Array("\(d.count):".utf8))
            out.append(d)
        case .list(let items):
            out.append(UInt8(ascii: "l"))
            for item in items { append(item, to: &out) }
            out.append(UInt8(ascii: "e"))
        case .dict(let dict):
            out.append(UInt8(ascii: "d"))
            // Keys are sorted as raw byte strings (BEP 3).
            for key in dict.keys.sorted(by: { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }) {
                append(.string(key), to: &out)
                append(dict[key]!, to: &out)
            }
            out.append(UInt8(ascii: "e"))
        }
    }
}
