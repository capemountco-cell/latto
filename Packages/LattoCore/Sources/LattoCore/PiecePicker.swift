import Foundation

public struct BlockRequest: Equatable, Sendable {
    public let piece: Int
    public let begin: Int
    public let length: Int
}

/// Decides which blocks to request, in streaming order.
///
/// Priority: the window right after each active reader's play-head (so playback
/// never starves), then the file's head/tail pieces (container headers and
/// indexes live there), then everything else sequentially from the play-head,
/// wrapping around. Urgent blocks that are slow to arrive are requested again
/// from a second peer (end-game for the play-head only).
public final class PiecePicker {
    public static let blockSize = 16 * 1024
    public static let webSeedOwner = -1

    public let pieceCount: Int
    public let pieceLength: Int
    public let totalLength: Int64
    public private(set) var have: Bitfield
    public private(set) var wanted: Range<Int>
    public private(set) var priorityPieces: [Int] = []
    public var windowPieces: Int
    public let maxInFlightPieces: Int
    public var requestTimeout: Double = 20
    public var duplicateAfter: Double = 2.5

    enum BlockState: Equatable {
        case free
        case requested(peers: [Int], at: Double)
        case done
    }

    struct InFlight {
        var blocks: [BlockState]
        var buffer: [UInt8]
        var doneCount: Int
    }

    private var inFlight: [Int: InFlight] = [:]
    private var readers: [Int: Int] = [:]

    public init(pieceCount: Int, pieceLength: Int, totalLength: Int64, have: Bitfield? = nil, memoryBudget: Int = 64 * 1024 * 1024) {
        self.pieceCount = pieceCount
        self.pieceLength = pieceLength
        self.totalLength = totalLength
        self.have = have ?? Bitfield(count: pieceCount)
        self.wanted = 0..<pieceCount
        self.windowPieces = max(4, min(64, (12 * 1024 * 1024) / max(1, pieceLength)))
        self.maxInFlightPieces = max(4, min(256, memoryBudget / max(1, pieceLength)))
    }

    // MARK: Geometry

    public func pieceSize(_ index: Int) -> Int {
        if index == pieceCount - 1 { return Int(totalLength - Int64(pieceLength) * Int64(pieceCount - 1)) }
        return pieceLength
    }

    public func blockCount(_ piece: Int) -> Int { (pieceSize(piece) + PiecePicker.blockSize - 1) / PiecePicker.blockSize }

    func blockLength(piece: Int, block: Int) -> Int {
        let size = pieceSize(piece)
        return min(PiecePicker.blockSize, size - block * PiecePicker.blockSize)
    }

    // MARK: Selection

    /// Limits downloading to `pieces` (the selected file) and marks head/tail pieces as high priority.
    public func select(pieces: Range<Int>) {
        wanted = pieces.clamped(to: 0..<pieceCount)
        var p: [Int] = []
        if !wanted.isEmpty {
            p.append(wanted.lowerBound)
            p.append(wanted.upperBound - 1)
            if wanted.count > 2 { p.append(wanted.upperBound - 2) }
        }
        priorityPieces = Array(Set(p)).sorted()
    }

    public func setReader(_ id: Int, piece: Int) { readers[id] = min(max(0, piece), pieceCount - 1) }
    public func removeReader(_ id: Int) { readers[id] = nil }
    public var readerPositions: [Int] { readers.values.sorted() }

    public var wantedComplete: Bool {
        for i in wanted where !have[i] { return false }
        return true
    }

    public var wantedHaveCount: Int { wanted.reduce(0) { $0 + (have[$1] ? 1 : 0) } }

    public func isInteresting(peerHas: (Int) -> Bool) -> Bool {
        for i in wanted where !have[i] && peerHas(i) { return true }
        return false
    }

    public var inFlightCount: Int { inFlight.count }

    /// Pieces near any play-head, in order.
    public func urgentPieces() -> [Int] {
        var heads = readerPositions
        if heads.isEmpty { heads = [wanted.lowerBound] }
        var out: [Int] = []
        var seen = Set<Int>()
        for h in heads {
            let start = max(h, wanted.lowerBound)
            let end = min(wanted.upperBound, start + windowPieces)
            if start < end {
                for i in start..<end where !have[i] && seen.insert(i).inserted { out.append(i) }
            }
        }
        return out
    }

    // MARK: Requests

    public func nextRequests(peer: Int, peerHas: (Int) -> Bool, max limit: Int, now: Double) -> [BlockRequest] {
        guard limit > 0 else { return [] }
        var out: [BlockRequest] = []
        let urgent = urgentPieces()
        let urgentSet = Set(urgent)
        // Only the first few urgent pieces get duplicate requests.
        let endgame = Set(urgent.prefix(3))

        func consider(_ piece: Int) -> Bool {
            guard piece >= 0, piece < pieceCount, !have[piece], peerHas(piece) else { return false }
            if inFlight[piece] == nil {
                guard inFlight.count < maxInFlightPieces || urgentSet.contains(piece) else { return false }
                inFlight[piece] = InFlight(blocks: Array(repeating: .free, count: blockCount(piece)),
                                           buffer: [UInt8](repeating: 0, count: pieceSize(piece)), doneCount: 0)
            }
            var entry = inFlight[piece]!
            defer { inFlight[piece] = entry }
            for b in 0..<entry.blocks.count {
                switch entry.blocks[b] {
                case .free:
                    entry.blocks[b] = .requested(peers: [peer], at: now)
                    out.append(BlockRequest(piece: piece, begin: b * PiecePicker.blockSize, length: blockLength(piece: piece, block: b)))
                case .requested(let peers, let at):
                    if endgame.contains(piece), !peers.contains(peer), peers.count < 3, now - at > duplicateAfter {
                        entry.blocks[b] = .requested(peers: peers + [peer], at: at)
                        out.append(BlockRequest(piece: piece, begin: b * PiecePicker.blockSize, length: blockLength(piece: piece, block: b)))
                    }
                case .done:
                    break
                }
                if out.count >= limit { return true }
            }
            return false
        }

        for p in urgent { if consider(p) { return out } }
        for p in priorityPieces { if consider(p) { return out } }
        let start = Swift.max(wanted.lowerBound, Swift.min(readerPositions.first ?? wanted.lowerBound, wanted.upperBound))
        if start < wanted.upperBound {
            for p in start..<wanted.upperBound { if consider(p) { return out } }
        }
        if wanted.lowerBound < start {
            for p in wanted.lowerBound..<start { if consider(p) { return out } }
        }
        return out
    }

    /// Stores a received block. Returns the whole piece once every block is in (unverified).
    public func blockReceived(piece: Int, begin: Int, data: Data) -> Data? {
        guard var entry = inFlight[piece], begin % PiecePicker.blockSize == 0 else { return nil }
        let b = begin / PiecePicker.blockSize
        guard b < entry.blocks.count, data.count == blockLength(piece: piece, block: b) else { return nil }
        if entry.blocks[b] == .done { return nil }
        // A web-seed claim has no buffer until a peer's end-game duplicate lands in it.
        if entry.buffer.isEmpty { entry.buffer = [UInt8](repeating: 0, count: pieceSize(piece)) }
        data.withUnsafeBytes { raw in
            entry.buffer.withUnsafeMutableBytes { dst in
                dst.baseAddress!.advanced(by: begin).copyMemory(from: raw.baseAddress!, byteCount: data.count)
            }
        }
        entry.blocks[b] = .done
        entry.doneCount += 1
        if entry.doneCount == entry.blocks.count {
            inFlight[piece] = nil
            return Data(entry.buffer)
        }
        inFlight[piece] = entry
        return nil
    }

    /// How much of a piece is here, 0…1: blocks received so far, or 1 once verified.
    public func pieceFraction(_ index: Int) -> Double {
        guard index >= 0, index < pieceCount else { return 0 }
        if have[index] { return 1 }
        guard let entry = inFlight[index], !entry.blocks.isEmpty else { return 0 }
        return Double(entry.doneCount) / Double(entry.blocks.count)
    }

    public func pieceVerified(_ index: Int) {
        have[index] = true
        inFlight[index] = nil
    }

    public func pieceFailed(_ index: Int) {
        inFlight[index] = nil
    }

    /// Frees every block a peer had requested (it choked us or disconnected).
    public func release(peer: Int) {
        for (piece, var entry) in inFlight {
            var changed = false
            for b in 0..<entry.blocks.count {
                if case .requested(let peers, let at) = entry.blocks[b], peers.contains(peer) {
                    let rest = peers.filter { $0 != peer }
                    entry.blocks[b] = rest.isEmpty ? .free : .requested(peers: rest, at: at)
                    changed = true
                }
            }
            if changed { store(piece, entry) }
        }
    }

    /// Frees requests that have been outstanding for too long.
    public func expire(now: Double) {
        for (piece, var entry) in inFlight {
            var changed = false
            for b in 0..<entry.blocks.count {
                if case .requested(_, let at) = entry.blocks[b], now - at > requestTimeout {
                    entry.blocks[b] = .free
                    changed = true
                }
            }
            if changed { store(piece, entry) }
        }
    }

    private func store(_ piece: Int, _ entry: InFlight) {
        let idle = entry.doneCount == 0 && entry.blocks.allSatisfy { $0 == .free }
        inFlight[piece] = idle ? nil : entry
    }

    /// True if `peer` still has a request out for this block (used to count outstanding requests).
    public func isRequested(piece: Int, begin: Int, by peer: Int) -> Bool {
        guard let entry = inFlight[piece] else { return false }
        let b = begin / PiecePicker.blockSize
        guard b < entry.blocks.count, case .requested(let peers, _) = entry.blocks[b] else { return false }
        return peers.contains(peer)
    }

    // MARK: Web seeds

    /// Claims a whole untouched piece for an HTTP web seed, in priority order.
    public func claimPieceForWebSeed(now: Double) -> Int? {
        func untouched(_ p: Int) -> Bool { !have[p] && inFlight[p] == nil }
        var candidates = urgentPieces() + priorityPieces
        let start = max(wanted.lowerBound, min(readerPositions.first ?? wanted.lowerBound, wanted.upperBound))
        candidates += Array(start..<wanted.upperBound) + Array(wanted.lowerBound..<start)
        guard inFlight.count < maxInFlightPieces + 8 else { return nil }
        for p in candidates where untouched(p) {
            inFlight[p] = InFlight(blocks: Array(repeating: .requested(peers: [PiecePicker.webSeedOwner], at: now), count: blockCount(p)),
                                   buffer: [], doneCount: 0)
            return p
        }
        return nil
    }

    /// Hands back a web-seed claim. Returns false if peers already finished the piece.
    public func webSeedFinished(piece: Int) -> Bool {
        if have[piece] { return false }
        if let entry = inFlight[piece], entry.buffer.isEmpty { inFlight[piece] = nil }
        return true
    }

    public func webSeedFailed(piece: Int) {
        guard let entry = inFlight[piece] else { return }
        if entry.buffer.isEmpty { inFlight[piece] = nil } else { release(peer: PiecePicker.webSeedOwner) }
    }
}
