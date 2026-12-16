import XCTest
@testable import LattoCore

final class LoadingProgressTests: XCTestCase {
    private func stats(_ phase: StreamPhase, known: Int = 0, meta: Double = 0, head: Double = 0) -> TorrentStats {
        var s = TorrentStats()
        s.phase = phase
        s.knownPeers = known
        s.metadataProgress = meta
        s.headProgress = head
        return s
    }

    func testStepsMapOntoRing() {
        XCTAssertEqual(LoadingProgress(stats: stats(.connecting), fileChosen: false).fraction, 0, accuracy: 1e-9)
        XCTAssertEqual(LoadingProgress(stats: stats(.connecting, known: 15), fileChosen: false).fraction, 0.05, accuracy: 1e-9)
        XCTAssertEqual(LoadingProgress(stats: stats(.connecting, known: 300), fileChosen: false).fraction, 0.10, accuracy: 1e-9)
        XCTAssertEqual(LoadingProgress(stats: stats(.fetchingMetadata, meta: 0.5), fileChosen: false).fraction, 0.20, accuracy: 1e-9)
        let buf = LoadingProgress(stats: stats(.buffering, head: 0.5), fileChosen: true)
        XCTAssertEqual(buf.step, .buffer)
        XCTAssertEqual(buf.fraction, 0.625, accuracy: 1e-9)
        XCTAssertEqual(buf.fill(of: .peers), 1)
        XCTAssertEqual(buf.fill(of: .info), 1)
        XCTAssertEqual(buf.fill(of: .buffer), 0.5)
        XCTAssertEqual(buf.fill(of: .play), 0)
        XCTAssertEqual(LoadingProgress(stats: stats(.streaming), fileChosen: true).step, .play)
    }

    func testWaitingForFileChoiceStaysOnInfo() {
        let p = LoadingProgress(stats: stats(.buffering, head: 0.4), fileChosen: false)
        XCTAssertEqual(p.step, .info)
        XCTAssertEqual(p.fraction, 0.30, accuracy: 1e-9)
    }

    func testNeverRunsBackwards() {
        let before = LoadingProgress(stats: stats(.buffering, head: 0.9), fileChosen: true)
        let dip = LoadingProgress(stats: stats(.buffering, head: 0), fileChosen: true).atLeast(before)
        XCTAssertEqual(dip.fraction, before.fraction, accuracy: 1e-9)
        XCTAssertEqual(dip.stepFraction, 0.9, accuracy: 1e-9)
        let next = LoadingProgress(stats: stats(.streaming), fileChosen: true).atLeast(before)
        XCTAssertEqual(next.step, .play)
        XCTAssertGreaterThan(next.fraction, before.fraction)
    }
}
