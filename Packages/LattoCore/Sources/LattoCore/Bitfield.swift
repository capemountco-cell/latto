import Foundation

public struct Bitfield: Equatable, Sendable {
    public private(set) var bytes: [UInt8]
    public let count: Int
    public private(set) var setCount: Int

    public init(count: Int) {
        self.count = count
        self.bytes = [UInt8](repeating: 0, count: (count + 7) / 8)
        self.setCount = 0
    }

    /// Builds from wire data; spare trailing bits are ignored.
    public init(data: Data, count: Int) {
        self.init(count: count)
        let src = [UInt8](data)
        for i in 0..<min(src.count, bytes.count) { bytes[i] = src[i] }
        if count % 8 != 0, !bytes.isEmpty {
            bytes[bytes.count - 1] &= UInt8(truncatingIfNeeded: 0xFF << (8 - count % 8))
        }
        setCount = bytes.reduce(0) { $0 + $1.nonzeroBitCount }
    }

    public static func full(count: Int) -> Bitfield {
        var b = Bitfield(count: count)
        for i in 0..<count { b[i] = true }
        return b
    }

    public subscript(index: Int) -> Bool {
        get {
            guard index >= 0 && index < count else { return false }
            return bytes[index >> 3] & (0x80 >> UInt8(index & 7)) != 0
        }
        set {
            guard index >= 0 && index < count else { return }
            let mask: UInt8 = 0x80 >> UInt8(index & 7)
            let was = bytes[index >> 3] & mask != 0
            if newValue == was { return }
            if newValue { bytes[index >> 3] |= mask; setCount += 1 }
            else { bytes[index >> 3] &= ~mask; setCount -= 1 }
        }
    }

    public var data: Data { Data(bytes) }
    public var isComplete: Bool { setCount == count }
}
