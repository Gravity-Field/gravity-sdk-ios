import XCTest
@testable import GravitySDK

final class PatchDeliveryReviewTests: XCTestCase {
    func testRejectAtBound() async throws {
        let f = TemporarySDKFixture()
        defer { withExtendedLifetime(f){} }
        let store = VisibleImpressionStore(fileURL:f.root.appendingPathComponent("store"))
        var e = VisibleImpressionStore.Entry(id:UUID(),scope:"s",campaignId:"a",contentId:"a",urls:["bad","retry"])
        let slack = VisibleImpressionStore.maximumBytes - (try JSONEncoder().encode([e]).count)
        e.urls[1] += String(repeating:"a",count:slack)
        try store.insert(e)
        XCTAssertNoThrow(try store.reject(id:e.id,url:"bad"))
        XCTAssertEqual(store.entries.first?.urls.count,1)
    }
    func testAllRejectedURLsAreDiscardedWithoutAcknowledgement() async throws {
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        server.setResponseHandler { _ in .init(json: [:], status: 400) }
        let store = VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json"))
        try store.insert(.init(id: UUID(), scope: "s", campaignId: "c", contentId: "c", urls: [server.url + "/one", server.url + "/two"]))
        let discarded = TestRequestRecorder<String>(), acknowledged = TestRequestRecorder<String>()
        let transport = EngagementTransport(session: .shared)
        let sender = VisibleImpressionDelivery(send: { try await transport.send(url: $0) }, retryable: EngagementTransport.isRetryable,
            sleep: { _ in }, store: store, discarded: { discarded.append($0.contentId) }, acknowledged: { acknowledged.append($0.contentId) })
        await sender.resumePending()
        await sender.stop()
        XCTAssertEqual(server.recorded.count, 2)
        XCTAssertEqual(discarded.values, ["c"])
        XCTAssertTrue(acknowledged.values.isEmpty)
        XCTAssertTrue(store.entries.isEmpty)
    }
}
