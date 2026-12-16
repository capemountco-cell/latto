import XCTest
@testable import LattoCore

final class PlayabilityTests: XCTestCase {
    func testFormatParsing() {
        let a = ReleaseFormat.parse("Josephine.2026.1080p.WEB-DL.DDP5.1.H.264-FLUX")
        XCTAssertEqual(a.video, .h264)
        XCTAssertEqual(a.audio, .eac3)
        XCTAssertTrue(a.playsNatively)

        let b = ReleaseFormat.parse("The.Bear.S02.2160p.DSNP.WEB-DL.DV.HDR.x265.10bit.DTS-HD.MA.5.1")
        XCTAssertEqual(b.video, .hevc10)
        XCTAssertEqual(b.audio, .dts)
        XCTAssertFalse(b.playsNatively)

        let c = ReleaseFormat.parse("Movie.2024.2160p.UHD.BluRay.REMUX.HEVC.TrueHD.Atmos.7.1")
        XCTAssertTrue(c.isRemux)
        XCTAssertEqual(c.audio, .truehd)

        XCTAssertEqual(ReleaseFormat.parse("Old.Film.1999.DVDRip.XviD.avi").video, .xvid)
        XCTAssertEqual(ReleaseFormat.parse("Show.S01E01.1080p.AV1.Opus").video, .av1)
        XCTAssertEqual(ReleaseFormat.parse("Big Buck Bunny").video, .unknown)
        // "dd" inside a word is not Dolby Digital.
        XCTAssertEqual(ReleaseFormat.parse("Paddington.2014.1080p.x264.AAC").audio, .aac)
    }

    func testDeadSwarmWontPlay() {
        let p = Playability.assess(name: "Film.2025.1080p.x264.AAC", sizeBytes: 2_000_000_000, listedSeeders: 0)
        XCTAssertEqual(p.tier, .dead)
        XCTAssertEqual(p.label, "Won't play")
    }

    func testLiveCountBeatsListed() {
        // Listed with 500 seeders, but nobody is actually seeding now.
        let p = Playability.assess(name: "Film.2025.1080p.x264.AAC", sizeBytes: 2_000_000_000, listedSeeders: 500,
                                   live: SwarmCount(seeders: 0, leechers: 0))
        XCTAssertEqual(p.tier, .dead)
        XCTAssertTrue(p.isLive)
        XCTAssertTrue(p.detail.contains("no one seeding now"))
    }

    func testHealthySwarmPlaysNow() {
        let p = Playability.assess(name: "Film.2025.1080p.WEB-DL.H.264.AAC", sizeBytes: 3_000_000_000, listedSeeders: 10,
                                   live: SwarmCount(seeders: 140, leechers: 20))
        XCTAssertEqual(p.tier, .great)
        XCTAssertGreaterThanOrEqual(p.score, 90)
        XCTAssertTrue(p.detail.hasPrefix("140 seeding now"))
    }

    func testFewSeedersIsSlow() {
        let p = Playability.assess(name: "Film.2025.1080p.x264", sizeBytes: 2_000_000_000, listedSeeders: 2)
        XCTAssertEqual(p.tier, .slow)
    }

    func testHugeRemuxWithSmallSwarmScoresLower() {
        let small = Playability.assess(name: "Film.2025.1080p.x264.AAC", sizeBytes: 3_000_000_000, listedSeeders: 12)
        let huge = Playability.assess(name: "Film.2025.2160p.REMUX.HEVC.TrueHD", sizeBytes: 70_000_000_000, listedSeeders: 12)
        XCTAssertLessThan(huge.score, small.score)
        XCTAssertTrue(huge.detail.contains("very large file"))
        XCTAssertTrue(huge.detail.contains("VLC"))
    }

    func testHistoryOverridesEstimate() {
        let failed = Playability.assess(name: "Film.x264", sizeBytes: 1_000_000_000, listedSeeders: 300, history: .failed)
        XCTAssertLessThan(failed.tier, .likely)
        XCTAssertTrue(failed.detail.hasPrefix("failed last time"))
        let played = Playability.assess(name: "Film.x264", sizeBytes: 1_000_000_000, listedSeeders: 1, history: .played)
        XCTAssertEqual(played.tier, .great)
    }

    func testScrapePackets() throws {
        let hashes = [Data(repeating: 1, count: 20), Data(repeating: 2, count: 20)]
        let req = TrackerProtocol.udpScrapeRequest(connectionId: 9, transactionId: 5, infoHashes: hashes)
        XCTAssertEqual(req.count, 16 + 40)
        XCTAssertEqual(Array(req[8..<12]), [0, 0, 0, 2])

        var resp = Data()
        BigEndian.put32(2, &resp); BigEndian.put32(5, &resp)
        BigEndian.put32(140, &resp); BigEndian.put32(9000, &resp); BigEndian.put32(12, &resp)
        BigEndian.put32(0, &resp); BigEndian.put32(3, &resp); BigEndian.put32(1, &resp)
        let counts = try TrackerProtocol.parseUDPScrapeResponse(resp, transactionId: 5, count: 2)
        XCTAssertEqual(counts, [SwarmCount(seeders: 140, leechers: 12, completed: 9000), SwarmCount(seeders: 0, leechers: 1, completed: 3)])
        XCTAssertThrowsError(try TrackerProtocol.parseUDPScrapeResponse(resp, transactionId: 6, count: 2))
        XCTAssertThrowsError(try TrackerProtocol.parseUDPScrapeResponse(resp, transactionId: 5, count: 3))
    }
}
