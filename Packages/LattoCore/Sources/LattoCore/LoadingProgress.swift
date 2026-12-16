import Foundation

/// What the loading screen shows before playback: which of the four steps
/// (Peers · Info · Buffer · Play) is running and how far along the whole start is.
/// Each step owns a fixed share of the ring, filled from real numbers:
/// peers found by trackers, metadata pieces received, and blocks of the first
/// video piece downloaded.
public struct LoadingProgress: Equatable, Sendable {
    public enum Step: Int, CaseIterable, Sendable {
        case peers, info, buffer, play
        public var label: String { ["Peers", "Info", "Buffer", "Play"][rawValue] }
    }

    public var step: Step
    /// 0…1 across all steps.
    public var fraction: Double
    /// 0…1 within the current step.
    public var stepFraction: Double

    /// Where each step sits on the ring.
    public static let ranges: [Step: ClosedRange<Double>] = [
        .peers: 0...0.10, .info: 0.10...0.30, .buffer: 0.30...0.95, .play: 0.95...1,
    ]

    /// Peers known from trackers and DHT that count as "found enough".
    static let peerTarget = 30.0

    public init(stats: TorrentStats, fileChosen: Bool) {
        let s: Step
        let within: Double
        switch stats.phase {
        case .connecting:
            s = .peers
            within = min(1, Double(stats.knownPeers) / Self.peerTarget)
        case .fetchingMetadata:
            s = .info
            within = stats.metadataProgress
        case .buffering:
            s = fileChosen ? .buffer : .info
            within = fileChosen ? stats.headProgress : 1
        case .streaming, .complete:
            s = fileChosen ? .play : .info
            within = fileChosen ? 0.5 : 1
        case .failed:
            s = .peers
            within = 0
        }
        let r = Self.ranges[s]!
        let w = max(0, min(1, within.isFinite ? within : 0))
        step = s
        stepFraction = w
        fraction = r.lowerBound + (r.upperBound - r.lowerBound) * w
    }

    /// The fill of one step's bar: full when passed, partial when current.
    public func fill(of other: Step) -> Double {
        if other.rawValue < step.rawValue { return 1 }
        if other == step { return stepFraction }
        return 0
    }

    /// Never let the ring run backwards (a piece can briefly drop out while it is verified).
    public func atLeast(_ previous: LoadingProgress?) -> LoadingProgress {
        guard let previous, previous.fraction > fraction, previous.step.rawValue >= step.rawValue else { return self }
        var p = self
        p.fraction = previous.fraction
        if previous.step == step { p.stepFraction = max(stepFraction, previous.stepFraction) }
        return p
    }
}
