import XCTest
@testable import EncoreKit

final class LiveTVTests: XCTestCase {
    private func addon(_ base: String, _ json: String) throws -> Addon {
        Addon(transportURL: URL(string: base + "/manifest.json")!,
              manifest: try JSONDecoder().decode(AddonManifest.self, from: Data(json.utf8)))
    }

    /// The shape USA TV Next and similar static add-ons use.
    private func usa() throws -> Addon {
        try addon("https://usa.test", #"""
        {"id":"usa","version":"2","name":"USA TV","types":["tv"],"idPrefixes":["ustv"],"resources":["catalog","stream","meta"],
         "catalogs":[{"type":"tv","id":"all","name":"USA TV","extra":[{"name":"genre","isRequired":false,"options":["Local","News","Kids","Music"]}]}]}
        """#)
    }

    private func stream(_ url: String, _ name: String = "SD", _ description: String = "") -> AddonStream {
        AddonStream(url: URL(string: url), name: name, description: description)
    }

    private func channel(_ id: String, _ name: String, _ categories: [String] = []) -> LiveChannel {
        LiveChannel(meta: MetaPreview(id: id, type: "tv", name: name), categories: categories)
    }

    func testLiveCatalogsAreNotHomeRows() throws {
        let usa = try usa()
        XCTAssertEqual(AddonService.homeCatalogs(from: [DefaultAddons.cinemeta, usa]).filter { $0.addon.id == usa.id }, [])
        XCTAssertEqual(AddonService.liveCatalogs(from: [DefaultAddons.cinemeta, usa]).map(\.catalog.id), ["all"])
    }

    func testLiveCatalogsSkipSearchOnlyOnes() throws {
        let other = try addon("https://o.test", #"""
        {"id":"o","version":"1","name":"O","types":["tv"],"resources":["catalog"],"catalogs":[
          {"type":"tv","id":"find","extra":[{"name":"search","isRequired":true}]},
          {"type":"tv","id":"bygenre","extra":[{"name":"genre","isRequired":true,"options":["A","B"]}]},
          {"type":"channel","id":"youtube"}]}
        """#)
        XCTAssertEqual(AddonService.liveCatalogs(from: [other]).map(\.catalog.id), ["bygenre"])
    }

    func testLineupTidiesNamesAndOrdersCategories() async throws {
        let http = MockTransport()
        http.on("usa.test/catalog/tv/all.json", #"""
        {"metas":[
          {"id":"ustv-1","type":"tv","name":"CNN","genre":"News","genres":["News"],"streams":[{"url":"https://a/1.m3u8"}]},
          {"id":"ustv-2","type":"tv","name":"CW ","genre":"Local","streams":[]},
          {"id":"ustv-3","type":"tv","name":"National Geographic  Wild","streams":[{"url":"https://a/3.m3u8"}]},
          {"broken":true}]}
        """#)
        let found = await AddonService(http: HTTPClient(transport: http)).liveLineup(from: [try usa()])
        let result = try XCTUnwrap(found)
        XCTAssertEqual(result.lineup.channels.map(\.name), ["CNN", "CW", "National Geographic Wild"])
        // The add-on's order (Local before News), only the ones in use, then a channel with no genre.
        XCTAssertEqual(result.lineup.categories, ["Local", "News", "USA TV"])
        XCTAssertEqual(result.maybeEmpty, ["ustv-2"])
        XCTAssertEqual(result.lineup.channels(in: "News").map(\.id), ["ustv-1"])
    }

    func testLineupIsNilWhenNothingAnswers() async throws {
        let http = MockTransport()
        let result = await AddonService(http: HTTPClient(transport: http, retryDelay: .milliseconds(1))).liveLineup(from: [try usa()])
        XCTAssertNil(result)
    }

    func testLineupReadsEveryPage() async throws {
        let paged = try addon("https://p.test", #"""
        {"id":"p","version":"1","name":"P","types":["tv"],"resources":["catalog"],"catalogs":[{"type":"tv","id":"c","extra":[{"name":"skip"}]}]}
        """#)
        let http = MockTransport()
        http.on("c/skip=2.json", #"{"metas":[{"id":"3","type":"tv","name":"Three"}]}"#)
        http.on("c/skip=3.json", #"{"metas":[]}"#)
        http.on("tv/c.json", #"{"metas":[{"id":"1","type":"tv","name":"One"},{"id":"2","type":"tv","name":"Two"}]}"#)
        let result = await AddonService(http: HTTPClient(transport: http)).liveLineup(from: [paged])
        XCTAssertEqual(result?.lineup.channels.map(\.id), ["1", "2", "3"])
    }

    func testFeedsTellEmptyFromUnanswered() async throws {
        let http = MockTransport()
        http.on("stream/tv/ustv-1.json", #"{"streams":[]}"#)
        let service = AddonService(http: HTTPClient(transport: http, retryDelay: .milliseconds(1)))
        let empty = await service.liveFeeds(channel("ustv-1", "A"), in: [try usa()])
        let unanswered = await service.liveFeeds(channel("ustv-2", "B"), in: [try usa()])
        XCTAssertEqual(empty, [])
        XCTAssertNil(unanswered)
    }

    func testFeedsKeepTheAddonsOrder() {
        let feeds = LiveFeed.playable([
            stream("https://a/audio.m3u8", "Audio"), stream("https://a/us.m3u8", "SD"),
            stream("http://1.2.3.4/x.m3u8", "FHD", "Unverified"), stream("https://a/us.m3u8", "HD"),
            AddonStream(infoHash: String(repeating: "a", count: 40)), stream("rtmp://a/b", "HD"),
        ])
        XCTAssertEqual(feeds.compactMap { $0.url?.absoluteString },
                       ["https://a/us.m3u8", "http://1.2.3.4/x.m3u8", "https://a/audio.m3u8"])
        XCTAssertEqual(LiveFeed.label(feeds[1], number: 2), "Feed 2 · FHD · Unverified")
    }

    func testTunerGoesFeedByFeedThenGivesSecondChances() {
        var tuner = LiveTuner(feeds: [stream("https://a/1.m3u8"), stream("https://a/2.m3u8")], title: "T")
        XCTAssertEqual(tuner.current?.feed, 0)
        XCTAssertEqual(tuner.current?.engine, .native)
        XCTAssertEqual(tuner.failed(.timedOut)?.feed, 1)       // silent: the next feed, not the same one again
        XCTAssertEqual(tuner.feedNumber, 2)
        let decoded = tuner.failed(.unplayable)                 // arrived but not playable: libmpv at once
        XCTAssertEqual(decoded?.feed, 1)
        XCTAssertEqual(decoded?.engine, .mpv)
        let last = tuner.failed(.unreachable)
        XCTAssertEqual(last?.feed, 0)
        XCTAssertEqual(last?.engine, .mpv)
        XCTAssertNil(tuner.failed(.timedOut))
        XCTAssertNil(tuner.current)
    }

    func testTunerIsBounded() {
        var tuner = LiveTuner(feeds: (0..<352).map { stream("https://a/\($0).m3u8") }, title: "T")
        var attempts = 1
        while tuner.failed(.timedOut) != nil { attempts += 1 }
        XCTAssertEqual(attempts, LiveTuner.maxFeeds + LiveTuner.maxSecondChances)
    }

    func testTunerStartsWithWhatWorked() {
        let feeds = (0..<20).map { stream("https://a/\($0).m3u8") }
        let memory = LiveMemory(url: feeds[15].url!, engine: .mpv)
        XCTAssertEqual(LiveTuner(feeds: feeds, title: "T", memory: memory).current?.feed, 15)
        XCTAssertEqual(LiveTuner(feeds: feeds, title: "T", memory: memory).current?.engine, .mpv)
        XCTAssertEqual(LiveTuner(feeds: feeds, title: "T", memory: memory, chosen: 3).current?.feed, 3)
        XCTAssertNil(LiveTuner(feeds: [], title: "T").current)
    }

    func testDroppedFeedReconnectsOnceThenMovesOn() {
        var tuner = LiveTuner(feeds: [stream("https://a/1.m3u8"), stream("https://a/2.m3u8")], title: "T")
        let now = Date()
        XCTAssertEqual(tuner.interrupted(at: now)?.feed, 0)
        XCTAssertEqual(tuner.interrupted(at: now.addingTimeInterval(20))?.feed, 1)
        XCTAssertEqual(tuner.interrupted(at: now.addingTimeInterval(200))?.feed, 1)
    }

    func testChangingChannelSkipsEmptyOnesAndWraps() {
        let list = [channel("a", "A"), channel("b", "B"), channel("c", "C")]
        XCTAssertEqual(LiveLineup.neighbor(of: "a", step: 1, in: list, skipping: ["b"])?.id, "c")
        XCTAssertEqual(LiveLineup.neighbor(of: "c", step: 1, in: list)?.id, "a")
        XCTAssertEqual(LiveLineup.neighbor(of: "a", step: -1, in: list)?.id, "c")
        XCTAssertEqual(LiveLineup.neighbor(of: "gone", step: 1, in: list)?.id, "a")
        XCTAssertNil(LiveLineup.neighbor(of: "a", step: 1, in: list, skipping: ["b", "c"]))
    }

    func testSearch() {
        let list = [channel("1", "HBO Family"), channel("2", "HBO"), channel("3", "A&E"), channel("4", "BBC News"), channel("5", "HBO 2")]
        XCTAssertEqual(LiveLineup.search("hbo", in: list).map(\.id), ["2", "1", "5"])
        XCTAssertEqual(LiveLineup.search("hbo2", in: list).map(\.id), ["5"])
        XCTAssertEqual(LiveLineup.search("a and e", in: list).map(\.id), ["3"])
        XCTAssertEqual(LiveLineup.search("news", in: list).map(\.id), ["4"])
        XCTAssertEqual(LiveLineup.search(" ", in: list), [])
    }

    func testKidsAndState() {
        XCTAssertTrue(channel("1", "Nick", ["Kids"]).isForKids)
        XCTAssertFalse(channel("2", "HBO", ["Premium"]).isForKids)
        var state = LiveTVState()
        for n in 0..<20 { state.watched(channel("\(n)", "C\(n)")) }
        state.watched(channel("15", "C15"))
        XCTAssertEqual(state.recents.count, LiveTVState.maxRecents)
        XCTAssertEqual(state.recents.prefix(2).map(\.id), ["15", "19"])
        state.toggleFavorite(channel("3", "C3"))
        XCTAssertTrue(state.isFavorite("3"))
        state.toggleFavorite(channel("3", "C3"))
        XCTAssertFalse(state.isFavorite("3"))
    }
}
