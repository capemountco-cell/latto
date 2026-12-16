import XCTest
@testable import LattoCore

final class BencodeTests: XCTestCase {
    func testRoundTrip() throws {
        let v: BValue = .dict(["b": .int(-42), "a": .list([.string("spam"), .int(0)]), "c": .dict([:])])
        let encoded = BEncoder.encode(v)
        XCTAssertEqual(String(decoding: encoded, as: UTF8.self), "d1:al4:spami0ee1:bi-42e1:cdee")
        XCTAssertEqual(try BDecoder.decode(encoded), v)
    }

    func testRejectsGarbage() {
        XCTAssertThrowsError(try BDecoder.decode(Data("i12".utf8)))
        XCTAssertThrowsError(try BDecoder.decode(Data("5:abc".utf8)))
        XCTAssertThrowsError(try BDecoder.decode(Data("ie".utf8)))
        XCTAssertThrowsError(try BDecoder.decode(Data("i1ei2e".utf8)))
        XCTAssertThrowsError(try BDecoder.decode(Data(String(repeating: "l", count: 100).utf8)))
    }

    func testPrefixDecodeReportsLength() throws {
        let data = Data("d8:msg_typei1e5:piecei0eeRAWBYTES".utf8)
        let (v, used) = try BDecoder.decodePrefix(data)
        XCTAssertEqual(v["piece"]?.int, 0)
        XCTAssertEqual(String(decoding: data[used...], as: UTF8.self), "RAWBYTES")
    }
}

final class SHA1Tests: XCTestCase {
    func testKnownVectors() {
        XCTAssertEqual(SHA1Hash.portable(Data("abc".utf8)).hexString, "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(SHA1Hash.portable(Data()).hexString, "da39a3ee5e6b4b0d3255bfef95601890afd80709")
        let long = Data(repeating: 0x61, count: 1_000)
        XCTAssertEqual(SHA1Hash.portable(long), SHA1Hash.hash(long))
    }
}

final class MagnetTests: XCTestCase {
    func testParsesWebTorrentMagnet() throws {
        let m = try MagnetLink(string: "magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10&dn=Sintel&tr=udp%3A%2F%2Fexplodie.org%3A6969&tr=wss%3A%2F%2Ftracker.btorrent.xyz&ws=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2F&xs=https%3A%2F%2Fwebtorrent.io%2Ftorrents%2Fsintel.torrent")
        XCTAssertEqual(m.infoHashHex, "08ada5a7a6183aae1e09d831df6748d566095a10")
        XCTAssertEqual(m.displayName, "Sintel")
        XCTAssertEqual(m.trackers, ["udp://explodie.org:6969", "wss://tracker.btorrent.xyz"])
        XCTAssertEqual(m.webSeeds, ["https://webtorrent.io/torrents/"])
        XCTAssertEqual(m.exactSources, ["https://webtorrent.io/torrents/sintel.torrent"])
        XCTAssertEqual(try MagnetLink(string: m.uriString), m)
    }

    func testBase32AndBareHash() throws {
        // Base32 of 20 zero bytes is 32 'A's.
        let m = try MagnetLink(string: "magnet:?xt=urn:btih:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&dn=a+b")
        XCTAssertEqual(m.infoHash, Data(repeating: 0, count: 20))
        XCTAssertEqual(m.displayName, "a b")
        XCTAssertEqual(MagnetLink.parse(userInput: "  DD8255ECDC7CA55FB0BBF81323D87062DB1F6D1C \n")?.infoHashHex, "dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c")
        XCTAssertNil(MagnetLink.parse(userInput: "hello"))
    }

    func testErrors() {
        XCTAssertThrowsError(try MagnetLink(string: "https://example.com")) { XCTAssertEqual($0 as? MagnetError, .notAMagnet) }
        XCTAssertThrowsError(try MagnetLink(string: "magnet:?dn=x")) { XCTAssertEqual($0 as? MagnetError, .missingInfoHash) }
        XCTAssertThrowsError(try MagnetLink(string: "magnet:?xt=urn:btih:zz")) { XCTAssertEqual($0 as? MagnetError, .invalidInfoHash) }
    }
}

final class TorrentInfoTests: XCTestCase {
    func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "torrent", subdirectory: "Fixtures"))
        return try Data(contentsOf: url)
    }

    func testParsesSintel() throws {
        let (info, trackers, seeds) = try TorrentInfo.parseTorrentFile(fixture("sintel"))
        XCTAssertEqual(info.infoHashHex, "08ada5a7a6183aae1e09d831df6748d566095a10")
        XCTAssertEqual(info.name, "Sintel")
        XCTAssertEqual(info.pieceLength, 131072)
        XCTAssertTrue(info.isMultiFile)
        XCTAssertEqual(info.defaultStreamFile?.name, "Sintel.mp4")
        XCTAssertEqual(info.defaultStreamFile?.length, 129241752)
        XCTAssertFalse(trackers.isEmpty)
        XCTAssertEqual(seeds, ["https://webtorrent.io/torrents/"])
        XCTAssertEqual(info.totalLength, info.files.reduce(0) { $0 + $1.length })
        // Piece range of the movie covers its bytes.
        let movie = info.defaultStreamFile!
        let range = info.pieceRange(forFile: movie.index)
        XCTAssertLessThanOrEqual(info.pieceOffset(range.lowerBound), movie.offset)
        XCTAssertGreaterThanOrEqual(info.pieceOffset(range.upperBound - 1) + Int64(info.pieceSize(range.upperBound - 1)), movie.offset + movie.length)
        // Re-parsing the raw info dictionary yields the same hash.
        XCTAssertEqual(try TorrentInfo(infoDictionary: info.rawInfo, expectedHash: info.infoHash), info)
        XCTAssertThrowsError(try TorrentInfo(infoDictionary: info.rawInfo, expectedHash: Data(repeating: 1, count: 20)))
    }

    func testWebSeedURLsAndSegments() throws {
        let (info, _, _) = try TorrentInfo.parseTorrentFile(fixture("big-buck-bunny"))
        let movie = try XCTUnwrap(info.defaultStreamFile)
        XCTAssertEqual(WebSeedMapper.url(base: "https://webtorrent.io/torrents/", info: info, file: movie)?.absoluteString,
                       "https://webtorrent.io/torrents/Big%20Buck%20Bunny/Big%20Buck%20Bunny.mp4")
        for p in [0, 1, info.pieceCount / 2, info.pieceCount - 1] {
            let segs = WebSeedMapper.segments(info: info, piece: p)
            XCTAssertEqual(segs.reduce(0) { $0 + $1.length }, info.pieceSize(p))
        }
    }
}

final class PeerWireTests: XCTestCase {
    func testHandshakeRoundTrip() throws {
        let h = Handshake(infoHash: Data(repeating: 7, count: 20), peerId: Data(repeating: 9, count: 20))
        let enc = h.encoded()
        XCTAssertEqual(enc.count, 68)
        let parsed = try Handshake.parse(enc)
        XCTAssertTrue(parsed.supportsExtensions)
        XCTAssertEqual(parsed.infoHash, h.infoHash)
    }

    func testFramerHandlesSplitMessages() throws {
        let msgs: [PeerMessage] = [.unchoke, .have(5), .request(index: 1, begin: 16384, length: 16384),
                                   .piece(index: 2, begin: 0, block: Data([1, 2, 3])), .keepAlive,
                                   .extended(id: 0, payload: Data("de".utf8)), .bitfield(Data([0xff, 0x80]))]
        var stream = Data()
        for m in msgs { stream.append(m.encoded()) }
        var framer = MessageFramer()
        var out: [PeerMessage] = []
        // Feed one byte at a time.
        for b in stream {
            framer.append(Data([b]))
            while let m = try framer.next() { out.append(m) }
        }
        XCTAssertEqual(out, msgs)
    }

    func testRejectsHugeMessage() {
        var framer = MessageFramer()
        framer.append(Data([0x7f, 0xff, 0xff, 0xff, 7]))
        XCTAssertThrowsError(try framer.next())
    }

    func testExtensionHandshakeAndMetadata() throws {
        let ours = ExtensionProtocol.ourHandshake(metadataSize: 1234)
        let parsed = try XCTUnwrap(ExtensionProtocol.parseHandshake(ours))
        XCTAssertEqual(parsed.messageIds["ut_metadata"], 1)
        XCTAssertEqual(parsed.metadataSize, 1234)

        var payload = BEncoder.encode(.dict(["msg_type": .int(1), "piece": .int(0), "total_size": .int(3)]))
        payload.append(Data([9, 8, 7]))
        XCTAssertEqual(ExtensionProtocol.parseMetadataMessage(payload), .data(piece: 0, totalSize: 3, payload: Data([9, 8, 7])))
    }

    func testMetadataAssembler() throws {
        let raw = Data((0..<40000).map { UInt8($0 % 251) })
        var asm = try XCTUnwrap(MetadataAssembler(totalSize: raw.count, infoHash: SHA1Hash.hash(raw)))
        XCTAssertEqual(asm.pieceCount, 3)
        XCTAssertEqual(asm.piecesToRequest(now: 100), [0, 1, 2])
        XCTAssertEqual(asm.piecesToRequest(now: 101), [])
        XCTAssertNil(asm.receive(piece: 0, data: raw.subdata(in: 0..<16384)))
        XCTAssertNil(asm.receive(piece: 2, data: raw.subdata(in: 32768..<40000)))
        XCTAssertEqual(asm.receive(piece: 1, data: raw.subdata(in: 16384..<32768)), raw)
    }

    func testPexAndCompactPeers() {
        let compact = Data([1, 2, 3, 4, 0x1a, 0xe1, 10, 0, 0, 1, 0, 80])
        XCTAssertEqual(PeerAddress.parseCompact(compact), [PeerAddress(host: "1.2.3.4", port: 6881), PeerAddress(host: "10.0.0.1", port: 80)])
        let pex = BEncoder.encode(.dict(["added": .bytes(compact)]))
        XCTAssertEqual(ExtensionProtocol.parsePex(pex).count, 2)
    }
}

final class TrackerTests: XCTestCase {
    func testHTTPResponse() throws {
        let body = BEncoder.encode(.dict(["interval": .int(900), "peers": .bytes(Data([127, 0, 0, 1, 0x1a, 0xe1])), "complete": .int(3)]))
        let r = try TrackerProtocol.parseHTTPResponse(body)
        XCTAssertEqual(r.interval, 900)
        XCTAssertEqual(r.peers, [PeerAddress(host: "127.0.0.1", port: 6881)])
        XCTAssertEqual(r.seeders, 3)
        let fail = BEncoder.encode(.dict(["failure reason": .string("nope")]))
        XCTAssertThrowsError(try TrackerProtocol.parseHTTPResponse(fail)) { XCTAssertEqual($0 as? TrackerError, .failure("nope")) }
    }

    func testAnnounceURLEncodesBinary() {
        let url = TrackerProtocol.announceURL(base: "http://t.example/announce?passkey=x", infoHash: Data([0x00, 0x41, 0xff] + Array(repeating: 0, count: 17)),
                                              peerId: Data(repeating: 0x2d, count: 20), port: 6881, downloaded: 0, left: 10, event: "started")
        XCTAssertNotNil(url)
        XCTAssertTrue(url!.absoluteString.contains("passkey=x&info_hash=%00A%FF"))
    }

    func testUDPPackets() throws {
        let c = TrackerProtocol.udpConnectRequest(transactionId: 77)
        XCTAssertEqual(c.count, 16)
        var resp = Data()
        BigEndian.put32(0, &resp); BigEndian.put32(77, &resp); BigEndian.put64(0xDEADBEEF, &resp)
        XCTAssertEqual(try TrackerProtocol.parseUDPConnectResponse(resp, transactionId: 77), 0xDEADBEEF)
        XCTAssertThrowsError(try TrackerProtocol.parseUDPConnectResponse(resp, transactionId: 78))

        let a = TrackerProtocol.udpAnnounceRequest(connectionId: 1, transactionId: 2, infoHash: Data(count: 20), peerId: Data(count: 20),
                                                   downloaded: 0, left: 100, event: 2, key: 3, port: 6881)
        XCTAssertEqual(a.count, 98)
        var ar = Data()
        BigEndian.put32(1, &ar); BigEndian.put32(2, &ar); BigEndian.put32(1800, &ar); BigEndian.put32(4, &ar); BigEndian.put32(9, &ar)
        ar.append(contentsOf: [8, 8, 8, 8, 0x1a, 0xe1])
        let r = try TrackerProtocol.parseUDPAnnounceResponse(ar, transactionId: 2)
        XCTAssertEqual(r.peers, [PeerAddress(host: "8.8.8.8", port: 6881)])
        XCTAssertEqual(r.seeders, 9)
    }
}

final class PiecePickerTests: XCTestCase {
    func makePicker(pieces: Int = 100, pieceLength: Int = 32768) -> PiecePicker {
        PiecePicker(pieceCount: pieces, pieceLength: pieceLength, totalLength: Int64(pieces * pieceLength - 1000))
    }

    func testStreamsFromReaderPosition() {
        let p = makePicker()
        p.windowPieces = 4
        p.setReader(1, piece: 50)
        let reqs = p.nextRequests(peer: 1, peerHas: { _ in true }, max: 4, now: 0)
        XCTAssertEqual(reqs.map(\.piece), [50, 50, 51, 51])
        XCTAssertEqual(reqs[1].begin, 16384)
    }

    func testHeadAndTailBeforeTheRest() {
        let p = makePicker()
        p.windowPieces = 2
        p.select(pieces: 10..<60)
        let reqs = p.nextRequests(peer: 1, peerHas: { _ in true }, max: 12, now: 0)
        // Window 10,11 then head/tail 58,59 then sequential 12,13.
        XCTAssertEqual(reqs.map(\.piece), [10, 10, 11, 11, 58, 58, 59, 59, 12, 12, 13, 13])
        XCTAssertFalse(reqs.contains { $0.piece < 10 || $0.piece >= 60 })
    }

    func testCompletesAndVerifiesPiece() {
        let p = makePicker(pieces: 4, pieceLength: 32768)
        let reqs = p.nextRequests(peer: 7, peerHas: { $0 == 3 }, max: 10, now: 0)
        // Last piece is short: 32768 - 1000 = 31768 bytes → 2 blocks.
        XCTAssertEqual(reqs.map(\.length), [16384, 15384])
        XCTAssertEqual(p.pieceFraction(3), 0)
        XCTAssertNil(p.blockReceived(piece: 3, begin: 0, data: Data(repeating: 1, count: 16384)))
        XCTAssertEqual(p.pieceFraction(3), 0.5)
        let full = p.blockReceived(piece: 3, begin: 16384, data: Data(repeating: 2, count: 15384))
        XCTAssertEqual(full?.count, 31768)
        p.pieceVerified(3)
        XCTAssertTrue(p.have[3])
        XCTAssertEqual(p.pieceFraction(3), 1)
        XCTAssertTrue(p.nextRequests(peer: 7, peerHas: { $0 == 3 }, max: 10, now: 0).isEmpty)
    }

    func testReleaseAndExpireFreeBlocks() {
        let p = makePicker()
        let a = p.nextRequests(peer: 1, peerHas: { _ in true }, max: 2, now: 0)
        XCTAssertEqual(a.count, 2)
        XCTAssertTrue(p.isRequested(piece: a[0].piece, begin: a[0].begin, by: 1))
        p.release(peer: 1)
        XCTAssertFalse(p.isRequested(piece: a[0].piece, begin: a[0].begin, by: 1))
        let b = p.nextRequests(peer: 2, peerHas: { _ in true }, max: 2, now: 10)
        XCTAssertEqual(b, a)
        p.expire(now: 100)
        XCTAssertEqual(p.nextRequests(peer: 3, peerHas: { _ in true }, max: 2, now: 100), a)
    }

    func testEndgameDuplicatesOnlyUrgentSlowBlocks() {
        let p = makePicker()
        p.windowPieces = 2
        _ = p.nextRequests(peer: 1, peerHas: { _ in true }, max: 4, now: 0) // pieces 0 and 1
        let early = p.nextRequests(peer: 2, peerHas: { $0 < 2 }, max: 4, now: 1)
        XCTAssertTrue(early.isEmpty)
        let late = p.nextRequests(peer: 2, peerHas: { $0 < 2 }, max: 4, now: 5)
        XCTAssertEqual(late.map(\.piece), [0, 0, 1, 1])
    }

    func testWebSeedClaims() {
        let p = makePicker()
        p.windowPieces = 2
        XCTAssertEqual(p.claimPieceForWebSeed(now: 0), 0)
        XCTAssertEqual(p.claimPieceForWebSeed(now: 0), 1)
        // Peers skip claimed pieces until the claim is slow.
        let reqs = p.nextRequests(peer: 1, peerHas: { _ in true }, max: 2, now: 1)
        XCTAssertEqual(reqs.map(\.piece), [2, 2])
        XCTAssertTrue(p.webSeedFinished(piece: 0))
        p.pieceVerified(0)
        p.webSeedFailed(piece: 1)
        XCTAssertEqual(p.claimPieceForWebSeed(now: 2), 1)
    }

    func testPeerBlocksCanCompleteAWebSeedClaim() {
        let p = makePicker(pieces: 10, pieceLength: 32768)
        p.windowPieces = 1
        XCTAssertEqual(p.claimPieceForWebSeed(now: 0), 0)
        // The web seed is slow; a peer duplicates the urgent piece and finishes it first.
        let reqs = p.nextRequests(peer: 5, peerHas: { $0 == 0 }, max: 4, now: 10)
        XCTAssertEqual(reqs.map(\.piece), [0, 0])
        XCTAssertNil(p.blockReceived(piece: 0, begin: 0, data: Data(repeating: 1, count: 16384)))
        XCTAssertEqual(p.blockReceived(piece: 0, begin: 16384, data: Data(repeating: 2, count: 16384))?.count, 32768)
        p.pieceVerified(0)
        // The late web-seed result is then ignored.
        XCTAssertFalse(p.webSeedFinished(piece: 0))
    }

    func testMemoryBudgetLimitsInFlight() {
        let p = PiecePicker(pieceCount: 1000, pieceLength: 4 * 1024 * 1024, totalLength: 4_000 * 1024 * 1024, memoryBudget: 16 * 1024 * 1024)
        p.windowPieces = 1
        _ = p.nextRequests(peer: 1, peerHas: { _ in true }, max: 10_000, now: 0)
        XCTAssertLessThanOrEqual(p.inFlightCount, 5)
    }
}

final class StoreAndHTTPTests: XCTestCase {
    func testStoreReadWriteAndState() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try PieceStore(directory: dir, totalLength: 1_000_000)
        try store.write(Data([1, 2, 3, 4]), at: 999_996)
        XCTAssertEqual(try store.read(at: 999_996, length: 4), Data([1, 2, 3, 4]))
        XCTAssertEqual(try store.read(at: 0, length: 2), Data([0, 0]))
        var bf = Bitfield(count: 10)
        bf[3] = true
        store.saveHave(bf)
        XCTAssertEqual(PieceStore.loadHave(directory: dir, count: 10), bf)
        PieceStore.saveInfo(Data("info".utf8), directory: dir)
        XCTAssertEqual(PieceStore.loadInfo(directory: dir), Data("info".utf8))
    }

    func testBitfieldIgnoresSpareBits() {
        let b = Bitfield(data: Data([0xff, 0xff]), count: 10)
        XCTAssertEqual(b.setCount, 10)
        XCTAssertTrue(b[9])
        XCTAssertFalse(b[10])
    }

    func testRangeParsing() {
        XCTAssertEqual(ByteRangeParser.parse("bytes=0-", length: 100), 0...99)
        XCTAssertEqual(ByteRangeParser.parse("bytes=10-19", length: 100), 10...19)
        XCTAssertEqual(ByteRangeParser.parse("bytes=90-500", length: 100), 90...99)
        XCTAssertEqual(ByteRangeParser.parse("bytes=-10", length: 100), 90...99)
        XCTAssertNil(ByteRangeParser.parse("bytes=100-", length: 100))
        XCTAssertNil(ByteRangeParser.parse(nil, length: 100))
    }

    func testRequestHead() throws {
        let raw = Data("GET /stream/abc/0/a.mp4 HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=0-1\r\n\r\n".utf8)
        let end = try XCTUnwrap(HTTPRequestHead.headEnd(in: raw))
        XCTAssertEqual(end, raw.count)
        let head = try XCTUnwrap(HTTPRequestHead.parse(raw.prefix(end)))
        XCTAssertEqual(head.method, "GET")
        XCTAssertEqual(head.path, "/stream/abc/0/a.mp4")
        XCTAssertEqual(head.headers["range"], "bytes=0-1")
    }
}

final class SearchTests: XCTestCase {
    func testMergeDeduplicatesByHash() {
        let a = SearchResult(infoHash: "AA", name: "X", sizeBytes: 1, seeders: 5, leechers: 0, source: "TPB", magnet: "m1")
        let b = SearchResult(infoHash: "aa", name: "X", sizeBytes: 1, seeders: 9, leechers: 0, source: "ext.to", magnet: nil)
        let c = SearchResult(infoHash: "bb", name: "Y", sizeBytes: 1, seeders: 7, leechers: 0, source: "Nyaa", magnet: "m2")
        let merged = SearchMerge.merge([[a, c], [b]])
        XCTAssertEqual(merged.map(\.id), ["aa", "bb"])
        XCTAssertEqual(merged[0].seeders, 9)
        XCTAssertEqual(merged[0].magnet, "m1")
        XCTAssertEqual(merged[0].source, "TPB, ext.to")
    }

    func testDecodesServerResponse() throws {
        let json = """
        {"query":"sintel","cached":false,"errors":[],"results":[{"infoHash":"08ada5a7a6183aae1e09d831df6748d566095a10","name":"Sintel","sizeBytes":129302391,"seeders":272,"leechers":104,"source":"Torrents-CSV","addedUnix":1682871531,"magnet":"magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10"}]}
        """
        let r = try JSONDecoder().decode(SearchResponse.self, from: Data(json.utf8))
        XCTAssertEqual(r.results.first?.seeders, 272)
        XCTAssertNil(r.results.first?.detailURL)
    }

    func testMagnetExtractionAndSizes() {
        let html = #"<a href="magnet:?xt=urn:btih:dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c&amp;dn=Big">x</a> <a href='magnet:?xt=urn:btih:dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c&amp;dn=Big'>dup</a>"#
        XCTAssertEqual(MagnetExtractor.magnets(in: html), ["magnet:?xt=urn:btih:dd8255ecdc7ca55fb0bbf81323d87062db1f6d1c&dn=Big"])
        XCTAssertEqual(SizeParser.bytes("1.5 GB"), 1_500_000_000)
        XCTAssertEqual(SizeParser.bytes("700 MiB"), 734_003_200)
        XCTAssertEqual(SizeParser.bytes("n/a"), 0)
    }

    func testScrapedRowConversion() {
        let row = ScrapedRow(title: " Ubuntu 24.04 Desktop ", href: "https://ext.to/ubuntu-123/", magnet: nil,
                             cells: ["Ubuntu 24.04 Desktop", "Software", "5.7 GB", "2 days", "1,204", "33"])
        let r = row.toResult(source: "ext.to")
        XCTAssertEqual(r?.name, "Ubuntu 24.04 Desktop")
        XCTAssertEqual(r?.seeders, 1204)
        XCTAssertEqual(r?.leechers, 33)
        XCTAssertEqual(r?.sizeBytes, 5_700_000_000)
        XCTAssertNil(r?.infoHash)
        XCTAssertNil(ScrapedRow(title: "ab", href: "x", magnet: nil, cells: []).toResult(source: "s"))
    }

    func testQualityAndKinds() {
        XCTAssertEqual(ReleaseInfo.quality(in: "Movie.2019.2160p.WEB"), "4K")
        XCTAssertEqual(ReleaseInfo.quality(in: "Movie 1080p x265"), "1080p")
        XCTAssertEqual(MediaKind(fileName: "a.MKV"), .video)
        XCTAssertFalse(MediaKind.isNativelyPlayable(fileName: "a.mkv"))
        XCTAssertTrue(MediaKind.isNativelyPlayable(fileName: "a.mp4"))
        XCTAssertEqual(MediaKind.mimeType(fileName: "x.mp4"), "video/mp4")
    }
}
