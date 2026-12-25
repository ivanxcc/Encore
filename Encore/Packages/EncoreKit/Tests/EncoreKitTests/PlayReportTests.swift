import XCTest
@testable import EncoreKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private final class Recorder: HTTPTransport, @unchecked Sendable {
    let status: Int, body: String
    private(set) var requests: [URLRequest] = []
    init(_ status: Int, _ body: String) { self.status = status; self.body = body }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

final class PlayReportTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func tracker() -> PlayTracker {
        PlayTracker(PlayReport(id: "p", title: "Dune", type: "movie", metaId: "tt1"), requestedAt: start)
    }

    func testCountsOnlyRealPlaying() {
        var t = tracker()
        XCTAssertNil(t.progressed(to: 5, at: start))   // no picture yet
        XCTAssertEqual(t.started(quality: "4K", source: "Add-on", mode: "direct", at: start + 1.5).startMs, 1500)
        for s in 0...20 { _ = t.progressed(to: Double(s), at: start + 2 + Double(s)) }
        XCTAssertEqual(t.report.watched, 20, accuracy: 0.01)
        _ = t.progressed(to: 20, at: start + 23)      // paused
        _ = t.progressed(to: 20, at: start + 500)
        _ = t.progressed(to: 21, at: start + 501)     // resumed
        XCTAssertEqual(t.report.watched, 21, accuracy: 0.01)
        _ = t.progressed(to: 3000, at: start + 502)   // a skip forward counts its second, not its distance
        XCTAssertEqual(t.report.watched, 22, accuracy: 0.01)
        _ = t.progressed(to: 3001, at: start + 9000)  // asleep
        XCTAssertEqual(t.report.watched, 22, accuracy: 0.01)
    }

    func testReportsOnceAMinuteAndOnceAtTheEnd() {
        var t = tracker()
        _ = t.started(quality: nil, source: nil, mode: "direct", at: start)
        let sent = (1...180).filter { t.progressed(to: Double($0), at: start + Double($0)) != nil }
        XCTAssertEqual(sent, [60, 120, 180])
        t.stalled(); t.sourceFailed()
        let end = t.ended()
        XCTAssertEqual([end?.stalls, end?.errors], [1, 1])
        XCTAssertEqual(end?.ended, true)
        XCTAssertNil(t.ended())
    }

    func testLeavingBeforeThePictureSaysNothingButAFailureIsTold() {
        var left = tracker(), failed = tracker()
        XCTAssertNil(left.ended())
        XCTAssertEqual(failed.ended(problem: "No sources were found")?.problem, "No sources were found")
    }

    func testReportIsSentAsTheAccountAndDevice() async throws {
        let net = Recorder(200, "{}")
        let cloud = CloudClient(base: URL(string: "https://cloud.test")!, transport: net, clientName: "Apple TV; 1.0 (2)")
        await cloud.report(PlayReport(id: "p", title: "Dune", type: "movie", metaId: "tt1"), authKey: "KEY")
        let request = try XCTUnwrap(net.requests.first)
        XCTAssertEqual(request.url?.path, "/v1/report")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Stremio KEY")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Encore-Client"), "Apple TV; 1.0 (2)")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: [String: Any]])
        XCTAssertEqual(body["play"]?["title"] as? String, "Dune")
    }

    func testAnAccountWaitingForApprovalIsToldSo() async {
        let net = Recorder(403, #"{"error":"Waiting for the owner.","pending":true}"#)
        let cloud = CloudClient(base: URL(string: "https://cloud.test")!, transport: net)
        do {
            _ = try await cloud.fetch(authKey: "KEY")
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? CloudClient.CloudError, .notApproved("Waiting for the owner."))
            XCTAssertEqual((error as? LocalizedError)?.errorDescription, "Waiting for the owner.")
        }
    }

    func testTheAccountIsNeverSentToTheIntroDB() async {
        let net = Recorder(500, "")
        let service = SkipSegmentService(http: HTTPClient(transport: net, retryDelay: .zero), proxy: URL(string: "https://cloud.test")!,
                                         proxyHeaders: ["Authorization": "Stremio KEY"])
        _ = await service.segments(metaID: "tt0903747", season: 2, episode: 3, duration: 2800)
        let keyed = net.requests.filter { $0.value(forHTTPHeaderField: "Authorization") != nil }
        XCTAssertFalse(keyed.isEmpty)
        XCTAssertTrue(keyed.allSatisfy { $0.url?.host == "cloud.test" })
        XCTAssertTrue(net.requests.contains { $0.url?.host == "api.theintrodb.org" })
    }
}
