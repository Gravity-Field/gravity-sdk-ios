import XCTest
@testable import GravitySDK

final class VisibleImpressionURLTests: XCTestCase {
    func testPermanentFirstURLDoesNotDropLaterURLs() async throws {
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        server.setResponseHandler { .init(json: [:], status: $0.path == "/bad" ? 400 : 200) }
        let store = VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json"))
        try store.insert(.init(id: UUID(), scope: "scope", campaignId: "campaign", contentId: "content", urls: [server.url + "/bad", server.url + "/good"]))
        let acknowledged = TestRequestRecorder<String>(), discarded = TestRequestRecorder<String>()
        let transport = EngagementTransport(session: .shared)
        let delivery = VisibleImpressionDelivery(send: { try await transport.send(url: $0) },
            retryable: EngagementTransport.isRetryable, sleep: { _ in }, store: store,
            discarded: { discarded.append($0.contentId) }, acknowledged: { acknowledged.append($0.contentId) })
        await delivery.resumePending()
        await delivery.resumePending()
        await delivery.stop()
        XCTAssertEqual(server.recorded.map(\.path), ["/bad", "/good"])
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertEqual(discarded.values, ["content"])
        XCTAssertTrue(acknowledged.values.isEmpty, "A rejected URL cannot produce a whole-event ACK")
    }

    func testRejectedAndDeliveredURLsAreNotResentAfterRestartWhileRemainingURLRetries() async throws {
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        let retries = TestRequestRecorder<String>()
        server.setResponseHandler {
            if $0.path == "/retry" { retries.append("retry") }
            return .init(json: [:], status: $0.path == "/bad" ? 400 : ($0.path == "/retry" && retries.values.count <= 3 ? 503 : 200))
        }
        let file = fixture.root.appendingPathComponent("visible.json")
        let store = VisibleImpressionStore(fileURL: file)
        try store.insert(.init(id: UUID(), scope: "scope", campaignId: "campaign", contentId: "content",
            urls: ["/delivered", "/bad", "/retry"].map { server.url + $0 }))
        let transport = EngagementTransport(session: .shared)
        let discarded = TestRequestRecorder<String>(), acknowledged = TestRequestRecorder<String>()
        func sender(_ store: VisibleImpressionStore) -> VisibleImpressionDelivery {
            VisibleImpressionDelivery(send: { try await transport.send(url: $0) }, retryable: EngagementTransport.isRetryable,
                sleep: { _ in }, store: store, discarded: { discarded.append($0.contentId) }, acknowledged: { acknowledged.append($0.contentId) })
        }
        let first = sender(store)
        await first.resumePending(); await first.stop()
        XCTAssertEqual(store.entries.first?.urls, [server.url + "/retry"])
        XCTAssertTrue(store.protects(scope: "scope", campaignId: "campaign"))
        XCTAssertTrue(discarded.values.isEmpty, "Keep the event until every URL has a terminal outcome")
        let restored = VisibleImpressionStore(fileURL: file)
        let second = sender(restored)
        await second.resumePending(); await second.stop()
        XCTAssertEqual(server.recorded.filter { $0.path == "/delivered" }.count, 1)
        XCTAssertEqual(server.recorded.filter { $0.path == "/bad" }.count, 1)
        XCTAssertEqual(server.recorded.filter { $0.path == "/retry" }.count, 4)
        XCTAssertTrue(restored.entries.isEmpty)
        XCTAssertEqual(discarded.values, ["content"])
        XCTAssertTrue(acknowledged.values.isEmpty)
    }
}
