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

    // MARK: Guide

    private let guideXML = """
    <?xml version="1.0"?><tv>
    <channel id="cnn.w"><display-name>CNN HD (Pacific)</display-name></channel>
    <channel id="cnn"><display-name lang="en">CNN HD</display-name></channel>
    <channel id="ae"><display-name>A&amp;E HD</display-name></channel>
    <channel id="abc"><display-name>ABC</display-name></channel>
    <programme start="20261231200000 -0500" stop="20261231210000 -0500" channel="cnn"><title lang="en">Live: News &amp; Views</title><desc>What&apos;s on.</desc><icon src="http://a/b.jpg?w=1&amp;h=2" /></programme>
    <programme start="20270101020000 +0000" stop="20270101030000 +0000" channel="cnn"><title>Later</title></programme>
    <programme start="20270101013000 +0000" stop="20270101023000 +0000" channel="cnn"><title>Overlaps</title></programme>
    <programme start="20270101010000 +0000" stop="20270101020000 +0000" channel="cnn.w"><title>Wrong coast</title></programme>
    <programme start="20270105010000 +0000" stop="20270105020000 +0000" channel="cnn"><title>Too far ahead</title></programme>
    <programme start="20270101010000 +0000" stop="20270101020000 +0000" channel="ae"><title>Café</title></programme>
    <programme start="20270101010000 +0000" stop="20270101020000 +0000" channel="abc"><title>Network show</title></programme>
    </tv>
    """

    private func read(_ size: Int) -> [String: [LiveProgram]] {
        let from = Date(timeIntervalSince1970: 1_798_765_200)   // 2027-01-01 01:00 UTC
        let reader = XMLTVReader(channels: [channel("1", "CNN"), channel("2", "A&E"), channel("3", "ABC")],
                                 from: from, to: from.addingTimeInterval(86_400))
        let bytes = Array(guideXML.utf8)
        for start in stride(from: 0, to: bytes.count, by: size) { reader.read(bytes[start..<min(start + size, bytes.count)]) }
        return reader.finish()
    }

    func testGuideReadsTheRightChannelsAndHours() {
        let guide = read(100_000)
        XCTAssertEqual(guide["1"]?.map(\.title), ["News & Views", "Later"])
        XCTAssertEqual(guide["1"]?.first?.summary, "What's on.")
        XCTAssertEqual(guide["1"]?.first?.image?.absoluteString, "http://a/b.jpg?w=1&h=2")
        XCTAssertEqual(guide["1"]?.first?.isLive, true)
        XCTAssertEqual(guide["1"]?.first?.start, Date(timeIntervalSince1970: 1_798_765_200))
        XCTAssertEqual(guide["2"]?.map(\.title), ["Café"])
        XCTAssertNil(guide["3"])   // a network's schedule isn't what a local station's feed shows
    }

    func testGuideReadsTheSameInPiecesOfAnySize() {
        for size in [1, 7, 64, 333] { XCTAssertEqual(read(size), read(100_000), "pieces of \(size)") }
    }

    func testGuideNames() {
        for (ours, theirs) in [("The Weather Channel", "The Weather Channel HD"), ("HBO 2", "HBO2 HD"), ("USA Network", "USA Network HD"),
                               ("MTV", "MTV - Music Television HD"), ("HGTV", "Home and Garden Television HD"), ("AWE", "AWE A Wealth of Entertainment HD"),
                               ("Crime + Investigation", "Crime and Investigation Network HD"), ("C-SPAN 1", "CSPAN"),
                               ("Showtime", "Paramount+ with Showtime HD"), ("Oprah Winfrey Network (OWN)", "Oprah Winfrey Network HD")] {
            XCTAssertEqual(GuideMatch.key(ours), GuideMatch.key(theirs), ours)
        }
        XCTAssertNotEqual(GuideMatch.key("Fox News"), GuideMatch.key("Fox"))
        XCTAssertNotEqual(GuideMatch.key("ESPN"), GuideMatch.key("ESPN 2"))
    }

    func testGuideOrder() {
        let names = GuideMatch.ordered([channel("1", "ABC"), channel("2", "Buzzr"), channel("3", "CNN"), channel("4", "ESPN"), channel("5", "AWE")]).map(\.name)
        XCTAssertEqual(names, ["ESPN", "CNN", "Buzzr", "AWE", "ABC"])
    }

    func testGzipHeader() {
        let plain = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3]) + Data(repeating: 9, count: 20)
        XCTAssertEqual(LiveGuideService.gzipBody(plain), 10)
        let named = Data([0x1f, 0x8b, 8, 8, 0, 0, 0, 0, 0, 3, 65, 66, 0]) + Data(repeating: 9, count: 20)
        XCTAssertEqual(LiveGuideService.gzipBody(named), 13)
        XCTAssertNil(LiveGuideService.gzipBody(Data("<html>not a guide</html>".utf8)))
    }

    func testGuideRowsHaveNoHoles() {
        let from = Date(timeIntervalSince1970: 1_798_765_200)
        let guide = LiveGuide(programs: read(100_000))
        let row = guide.row("1", from: from.addingTimeInterval(1800), to: from.addingTimeInterval(4 * 3600))
        XCTAssertEqual(row.map { $0.program?.title }, ["News & Views", "Later", nil])
        XCTAssertEqual(row.first?.start, from.addingTimeInterval(1800))
        for (a, b) in zip(row, row.dropFirst()) { XCTAssertEqual(a.end, b.start) }
        XCTAssertEqual(guide.row("nothing", from: from, to: from.addingTimeInterval(60)).count, 1)
    }
}
