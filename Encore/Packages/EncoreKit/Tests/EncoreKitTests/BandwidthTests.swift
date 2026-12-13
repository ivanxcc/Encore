import XCTest
@testable import EncoreKit

final class BandwidthTests: XCTestCase {
    private let addonJSON = #"{"id":"s","name":"S","version":"1.0.0","resources":["stream"],"types":["movie"]}"#

    private func ranked(_ streams: [AddonStream], bandwidth: Bandwidth?) throws -> [RankedStream] {
        let addon = Addon(transportURL: URL(string: "https://s.test/manifest.json")!,
                          manifest: try JSONDecoder().decode(AddonManifest.self, from: Data(addonJSON.utf8)))
        return StreamRanking.rank([StreamGroup(addon: addon, streams: streams)], preferences: StreamPreferences(),
                                  torrentsPlayable: false, bandwidth: bandwidth)
    }

    // A 2½-hour film: a 75 GB remux is about 72 Mbit/s, a 20 GB WEB-DL 19, a 10 GB 1080p 10.
    private let remux = AddonStream(url: URL(string: "https://tb/remux.mkv")!, name: "[TB+] 4K", title: "Movie.2160p.UHD.BluRay.REMUX.HDR.HEVC.TrueHD.Atmos\n💾 75 GB")
    private let web = AddonStream(url: URL(string: "https://tb/web.mkv")!, name: "[TB+] 4K", title: "Movie.2160p.WEB-DL.DV.HDR.HEVC.DDP5.1\n💾 20 GB")
    private let hd = AddonStream(url: URL(string: "https://tb/hd.mkv")!, name: "[TB+] 1080p", title: "Movie.1080p.WEB-DL.x264\n💾 10 GB")
    private let runtime: TimeInterval = 150 * 60

    func testRuntimeFromText() {
        XCTAssertEqual(Bandwidth.runtime(from: "148 min"), 148 * 60)
        XCTAssertEqual(Bandwidth.runtime(from: "2h 28min"), 148 * 60)
        XCTAssertEqual(Bandwidth.runtime(from: "1 h 5 m"), 65 * 60)
        XCTAssertNil(Bandwidth.runtime(from: ""))
        XCTAssertNil(Bandwidth.runtime(from: "N/A"))
    }

    func testBitrateFromSizeAndRuntime() {
        let rate = Bandwidth.bitrate(of: StreamTraits(remux), runtime: runtime)!
        XCTAssertEqual(rate / 1e6, 71.6, accuracy: 0.5)   // sizes are read as GiB
        XCTAssertNil(Bandwidth.bitrate(of: StreamTraits(remux), runtime: nil))
    }

    func testWithoutAMeasurementTheRemuxStillLeads() throws {
        XCTAssertEqual(try ranked([web, remux, hd], bandwidth: nil).first?.stream.url, remux.url)
    }

    func testOnASlowerConnectionTheWebDLLeads() throws {
        // 60 Mbit/s measured: the remux (72) does not fit, the 4K WEB-DL (19) does.
        let order = try ranked([remux, web, hd], bandwidth: Bandwidth(bitsPerSecond: 60e6, runtime: runtime))
        XCTAssertEqual(order.first?.stream.url, web.url)
        XCTAssertEqual(order.last?.stream.url, remux.url)
    }

    func testOnAFastConnectionTheRemuxStaysFirst() throws {
        let order = try ranked([web, remux, hd], bandwidth: Bandwidth(bitsPerSecond: 400e6, runtime: runtime))
        XCTAssertEqual(order.first?.stream.url, remux.url)
    }

    func testAdjustingAfterwardsMatchesRankingWithTheSpeed() throws {
        let speed = Bandwidth(bitsPerSecond: 60e6, runtime: runtime)
        let direct = try ranked([remux, web, hd], bandwidth: speed).map(\.stream.url)
        let later = StreamRanking.adjust(try ranked([remux, web, hd], bandwidth: nil), for: speed).map(\.stream.url)
        XCTAssertEqual(direct, later)
        // A ready remux that doesn't fit still beats a fitting source that isn't ready.
        let uncached = AddonStream(url: URL(string: "https://tb/slow.mkv")!, name: "[TB download] 1080p", title: "Movie.1080p.WEB-DL\n💾 8 GB")
        let order = StreamRanking.adjust(try ranked([remux, uncached], bandwidth: nil), for: speed)
        XCTAssertEqual(order.first?.stream.url, remux.url)
    }

    func testASmootherSourceIsSharpWhenOneFits() throws {
        let all = try ranked([remux, web, hd], bandwidth: nil)
        let playing = all.first { $0.stream.url == remux.url }!
        let speed = Bandwidth(bitsPerSecond: 40e6, runtime: runtime)
        XCTAssertEqual(speed.smoother(than: playing, in: all)?.stream.url, web.url)
        // Very slow: the 1080p.
        let slow = Bandwidth(bitsPerSecond: 15e6, runtime: runtime)
        XCTAssertEqual(slow.smoother(than: playing, in: all)?.stream.url, hd.url)
        // Nothing lighter fits: nothing to offer.
        XCTAssertNil(Bandwidth(bitsPerSecond: 5e6, runtime: runtime).smoother(than: playing, in: all))
    }
}
