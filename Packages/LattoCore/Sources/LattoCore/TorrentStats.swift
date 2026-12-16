import Foundation

public enum StreamPhase: Equatable, Sendable {
    case connecting
    case fetchingMetadata
    case buffering
    case streaming
    case complete
    case failed(String)
}

public struct TorrentStats: Equatable, Sendable {
    public var phase: StreamPhase = .connecting
    public var name: String = ""
    public var downloadRate: Double = 0
    public var connectedPeers: Int = 0
    public var knownPeers: Int = 0
    public var activeWebSeeds: Int = 0
    public var metadataProgress: Double = 0
    public var fileProgress: Double = 0
    public var downloadedBytes: Int64 = 0
    public var bufferedAhead: Int64 = 0
    public var selectedFile: Int?
    /// The first pieces of the selected file are on disk, so a player can open it.
    public var headReady: Bool = false
    /// How much of the piece the player needs first has arrived, 0…1.
    public var headProgress: Double = 0
    /// Bytes in that first piece, for "x of y MB" text.
    public var headBytes: Int64 = 0
    /// Diagnostics for a stream that won't start: trackers that answered (of all
    /// tried), peers dialled, and peers that ever completed a handshake.
    public var trackersAnswered: Int = 0
    public var trackersTotal: Int = 0
    public var peersTried: Int = 0
    public var peersAnswered: Int = 0
    public init() {}
}
