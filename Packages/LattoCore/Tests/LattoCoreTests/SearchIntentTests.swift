import XCTest
@testable import LattoCore

final class SearchIntentTests: XCTestCase {
    func testLatestEpisodePhrasings() {
        for q in ["vision quest latest episode", "give me the latest episode of vision quest the tv show",
                  "Vision Quest newest episode", "watch the most recent episode of vision quest please",
                  "vision quest new ep"] {
            let i = SearchIntent.parse(q)
            XCTAssertEqual(i.title, "vision quest", q)
            XCTAssertTrue(i.wantsLatest, q)
            XCTAssertEqual(i.kind, .show, q)
        }
    }

    func testEpisodeCodes() {
        var i = SearchIntent.parse("severance s2e3")
        XCTAssertEqual(i.title, "severance"); XCTAssertEqual(i.season, 2); XCTAssertEqual(i.episode, 3)
        i = SearchIntent.parse("Fargo season 5 episode 3 in 4k")
        XCTAssertEqual(i.title, "fargo"); XCTAssertEqual(i.season, 5); XCTAssertEqual(i.episode, 3); XCTAssertEqual(i.quality, "4K")
        i = SearchIntent.parse("episode 4 of the bear season 2")
        XCTAssertEqual(i.title, "the bear"); XCTAssertEqual(i.season, 2); XCTAssertEqual(i.episode, 4)
        i = SearchIntent.parse("the office 3x05")
        XCTAssertEqual(i.title, "the office"); XCTAssertEqual(i.season, 3); XCTAssertEqual(i.episode, 5)
        i = SearchIntent.parse("shogun complete season 1")
        XCTAssertEqual(i.title, "shogun"); XCTAssertEqual(i.season, 1); XCTAssertNil(i.episode); XCTAssertTrue(i.wantsSeasonPack)
    }

    func testTitlesThatLookLikeRequestWords() {
        XCTAssertEqual(SearchIntent.parse("house of the dragon latest episode").title, "house of the dragon")
        XCTAssertEqual(SearchIntent.parse("the truman show").title, "the truman show")
        XCTAssertEqual(SearchIntent.parse("ocean's 11").title, "ocean's 11")
        XCTAssertEqual(SearchIntent.parse("blade runner 2049").title, "blade runner 2049")
        XCTAssertEqual(SearchIntent.parse("1917").title, "1917")
        XCTAssertEqual(SearchIntent.parse("finding nemo").title, "finding nemo")
        let dune = SearchIntent.parse("dune 2021 movie 1080p")
        XCTAssertEqual(dune.title, "dune"); XCTAssertEqual(dune.year, 2021); XCTAssertEqual(dune.kind, .movie); XCTAssertEqual(dune.quality, "1080p")
        XCTAssertEqual(SearchIntent.parse("Interstellar").title, "interstellar")
    }

    func testReleaseNameParsing() {
        var n = ReleaseName("www.UIndex.org    -    VisionQuest S01E08 Forever 1080p DSNP WEB-DL DDP5 1 Atmos H 264-RAWR")
        XCTAssertTrue(n.cleaned.hasPrefix("VisionQuest S01E08"))
        XCTAssertEqual(n.season, 1); XCTAssertEqual(n.episode, 8); XCTAssertFalse(n.isSeasonPack)
        n = ReleaseName("VisionQuest.S01.Complete.1080p.WEBRip.10Bit.DDP5.1.x265-NeoNoir")
        XCTAssertEqual(n.season, 1); XCTAssertNil(n.episode); XCTAssertTrue(n.isSeasonPack)
        n = ReleaseName("VisionQuest (2026) Season 1 S01 (2160p DV HDR)")
        XCTAssertEqual(n.season, 1); XCTAssertTrue(n.isSeasonPack); XCTAssertEqual(n.year, 2026)
        n = ReleaseName("VisionQuest S01E06 Deadlock 1080p DSNP WEB-DL[EZTVx.to].mkv")
        XCTAssertEqual(n.episode, 6)
    }

    private func r(_ name: String, _ seeders: Int) -> SearchResult {
        SearchResult(infoHash: String(repeating: String(name.count % 10), count: 40), name: name, sizeBytes: 1, seeders: seeders, leechers: 0, source: "T", magnet: nil)
    }

    func testRanksLatestEpisodeFirstAndDropsJunk() {
        let results = [
            r("VisionQuest.S01.Complete.1080p.WEBRip.x265-NeoNoir", 1274),
            r("VisionQuest S01E03 1080p WEB h264-ETHEL", 1188),
            r("VisionQuest S01E08 Forever 1080p WEB H264-MeGusta.exe", 145),
            r("www.UIndex.org    -    VisionQuest S01E08 Forever 1080p DSNP WEB-DL DDP5 1 Atmos H 264-RAWR", 124),
            r("VisionQuest S01E08 1080p WEB x265-RMTeam.mkv", 20),
            r("Vision Quest 1985 1080p BluRay", 300),
            r("Quest for Camelot 1998 DVDRip", 900),
            r("Marvel Phase 6 trailer compilation", 2000),
        ]
        let intent = SearchIntent.parse("vision quest latest episode")
        let ranked = SearchRanker.rank(results, intent: intent, titles: [intent.title, "VisionQuest"], target: (1, 8))
        let names = ranked.map(\.result.name)
        XCTAssertFalse(names.contains { $0.hasSuffix(".exe") })
        XCTAssertFalse(names.contains { $0.contains("Camelot") || $0.contains("Marvel") })
        XCTAssertTrue(names[0].contains("S01E08"))
        XCTAssertTrue(names[1].contains("S01E08"))
        XCTAssertTrue(ranked[0].exact)
        // The season pack holds episode 8 and comes before other single episodes.
        let pack = names.firstIndex { $0.contains("Complete") }!
        let e03 = names.firstIndex { $0.contains("S01E03") }!
        XCTAssertLessThan(pack, e03)
    }

    func testPlainTitleFiltersUnrelated() {
        let results = [r("Interstellar 2014 2160p UHD BluRay x265", 500), r("Interstellar Wars 2016 DVDRip", 30),
                       r("Stellar Blade OST FLAC", 4000), r("Interstellar.2014.1080p.BluRay.x264", 800)]
        let intent = SearchIntent.parse("interstellar")
        let ranked = SearchRanker.rank(results, intent: intent, titles: [intent.title])
        XCTAssertFalse(ranked.contains { $0.result.name.contains("Stellar Blade") })
        XCTAssertTrue(ranked[0].result.name.hasPrefix("Interstellar.2014.1080p") || ranked[0].result.name.hasPrefix("Interstellar 2014"))
    }

    func testQueryPlan() {
        let intent = SearchIntent.parse("vision quest latest episode")
        XCTAssertEqual(SearchPlan.queries(intent: intent, officialTitle: "VisionQuest", target: (1, 8)),
                       ["VisionQuest S01E08", "vision quest S01E08", "VisionQuest", "vision quest"])
        let movie = SearchIntent.parse("dune 2021 movie")
        XCTAssertEqual(SearchPlan.queries(intent: movie, officialTitle: nil, target: nil), ["dune.2021", "dune 2021", "dune"])
        let jo = SearchIntent.parse("Josephine")
        XCTAssertEqual(SearchPlan.queries(intent: jo, officialTitle: "Josephine", target: nil, movieYear: 2026), ["Josephine.2026", "Josephine 2026", "Josephine"])
        XCTAssertEqual(SearchPlan.cleanTitle("Grey's Anatomy"), "Greys Anatomy")
    }

    func testDecodesTVMaze() throws {
        let json = """
        {"id":64950,"name":"VisionQuest","premiered":"2026-10-13","status":"To Be Determined",
         "image":{"medium":"https://x/m.jpg","original":"https://x/o.jpg"},
         "_embedded":{"previousepisode":{"name":"Forever","season":1,"number":8,"airdate":"2026-11-10"}}}
        """
        let show = try JSONDecoder().decode(TVShowInfo.self, from: Data(json.utf8))
        XCTAssertEqual(show.name, "VisionQuest")
        XCTAssertEqual(show.latestAired?.season, 1)
        XCTAssertEqual(show.latestAired?.number, 8)
        XCTAssertNil(show.upcoming)
        XCTAssertTrue(TVShowInfo.searchURL("vision quest").absoluteString.contains("singlesearch/shows?q=vision%20quest"))
    }

    func testJosephineFindsTheFilmNotNamesakes() {
        let results = [
            r("[OnlyFans] Josephine Jackson Darkstalkers Resurrection (2026)[720p][xFans].mp4", 146),
            r("[AuntJudysXXX] Josephine Keep the Water Going (26.07.26)[720p][x264][xFans].mp4", 32),
            r("MomWantsToBreed 24 06 19 Josephine Jackson Stepmom Cant Resist", 26),
            r("Vampired 25 05 16 Emiri Momota Josephine Jackson And Maria Naga", 26),
            r("MetArt - Fedra, Josephine Jane, Julia Morozzi, Maisie - 4 sets, 486 photos", 25),
            r("Quinn, Josephine - Como el mundo creo Occidente [79810] (r1.0).epub", 24),
            r("AuntJudysXXX 26 07 26 Josephine XXX 1080p MP4-WRB [XC]", 18),
            r("Beyond Oak Island S02E05 The Lost Josephine Mine 720p WEB h264-K", 11),
            r("Josephine.Ange.Gardien.S22E02.Part.2.FRENCH.1080p.WEB.H264-AMB3R", 5),
            r("Josephine.2026.CAM.720p.EN-CinemaCity", 9),
            r("Josephine.2026.CAM.1080p.EN-CinemaCity", 5),
        ]
        let intent = SearchIntent.parse("Josephine")
        let ranked = SearchRanker.rank(results, intent: intent, titles: ["josephine", "Josephine"], knownYear: 2026)
        let names = ranked.map(\.result.name)
        XCTAssertEqual(Array(names.prefix(2)), ["Josephine.2026.CAM.720p.EN-CinemaCity", "Josephine.2026.CAM.1080p.EN-CinemaCity"])
        XCTAssertFalse(names.contains { $0.contains("Jackson") || $0.contains("XXX") || $0.contains("MetArt") || $0.hasSuffix(".epub") || $0.contains("Oak Island") })
        XCTAssertEqual(ReleaseInfo.quality(in: names[0]), "CAM")
        XCTAssertEqual(ReleaseName("Josephine.2026.CAM.720p.EN-CinemaCity").titlePart, "Josephine")
    }

    func testIMDbSuggestions() {
        let json = """
        {"d":[{"id":"/best-of/","l":"Best Of"},
          {"i":{"imageUrl":"https://img/jo.jpg"},"id":"tt32321285","l":"Josephine","q":"feature","qid":"movie","y":2026,"s":"Channing Tatum"},
          {"id":"tt0000001","l":"Josephine","qid":"movie","y":1938},
          {"id":"nm2907225","l":"Joséphine Jobert"},
          {"id":"tt23112594","l":"VisionQuest","qid":"tvMiniSeries","y":2026},
          {"id":"tt0090270","l":"Vision Quest","qid":"movie","y":1985}]}
        """
        let all = TitleSuggestion.parse(Data(json.utf8))
        XCTAssertEqual(all.count, 4)
        let jo = TitleSuggestion.best(all, for: SearchIntent.parse("josephine"))
        XCTAssertEqual(jo?.year, 2026); XCTAssertEqual(jo?.kind, .movie); XCTAssertEqual(jo?.posterURL, "https://img/jo.jpg")
        XCTAssertEqual(TitleSuggestion.best(all, for: SearchIntent.parse("josephine 1938"))?.imdbID, "tt0000001")
        XCTAssertEqual(TitleSuggestion.best(all, for: SearchIntent.parse("vision quest latest episode"))?.title, "VisionQuest")
        XCTAssertEqual(TitleSuggestion.best(all, for: SearchIntent.parse("the movie vision quest"))?.year, 1985)
        XCTAssertEqual(TitleSuggestion.url(for: "Vision Quest")?.absoluteString, "https://v2.sg.media-imdb.com/suggestion/v/vision%20quest.json")
    }

    func testCoverLookup() {
        let film = CoverLookup.intent(forRelease: "Josephine.2026.CAM.1080p.x264")
        XCTAssertEqual(film?.title, "josephine")
        XCTAssertEqual(film?.year, 2026)
        XCTAssertEqual(film?.kind, .any)
        let show = CoverLookup.intent(forRelease: "VisionQuest.S01E08.1080p.WEB.h264")
        XCTAssertEqual(show?.title, "visionquest")
        XCTAssertEqual(show?.kind, .show)
        XCTAssertNil(CoverLookup.intent(forRelease: "1080p.x264"))
        let base = URL(string: "https://x.supabase.co")!
        XCTAssertEqual(CoverLookup.endpoint(base: base, imdbID: "tt1375666")?.absoluteString,
                       "https://x.supabase.co/functions/v1/latto-posters?imdb=tt1375666&width=300")
        XCTAssertNil(CoverLookup.endpoint(base: base, imdbID: "nope"))
    }

    func testDisplayTitle() {
        XCTAssertEqual(ReleaseName.displayTitle("VisionQuest.S01E07.Impossible.1080p.WEB.h264-RAWR[EZTVx.to].mkv"), "VisionQuest · S01E07")
        XCTAssertEqual(ReleaseName.displayTitle("Josephine.2026.CAM.1080p.x264.mp4"), "Josephine (2026)")
        XCTAssertEqual(ReleaseName.displayTitle("The.Bear.S02.COMPLETE.720p"), "The Bear · Season 2")
        XCTAssertEqual(ReleaseName.displayTitle("Big Buck Bunny.mp4"), "Big Buck Bunny")
    }
}
