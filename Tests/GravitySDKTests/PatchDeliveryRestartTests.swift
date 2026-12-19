import XCTest
@testable import GravitySDK

final class PatchDeliveryRestartTests: XCTestCase {
    func testPermanentRejectionAtCapacitySurvivesRestart() async throws {
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        server.setResponseHandler { .init(json: [:], status: $0.path == "/bad" ? 400 : 503) }
        let file = fixture.root.appendingPathComponent("visible.json")
        let id = UUID()
        var entry = VisibleImpressionStore.Entry(id: id, scope: "s", campaignId: "c", contentId: "", urls: [server.url + "/bad", server.url + "/retry"])
        let slack = VisibleImpressionStore.maximumBytes - (try JSONEncoder().encode([entry]).count)
        entry = .init(id: id, scope: "s", campaignId: "c", contentId: String(repeating: "a", count: slack), urls: entry.urls, createdAt: entry.createdAt)
        let store = VisibleImpressionStore(fileURL: file)
        try store.insert(entry)
        XCTAssertEqual(try Data(contentsOf: file).count, VisibleImpressionStore.maximumBytes)
        let transport = EngagementTransport(session: .shared)
        func sender(_ store: VisibleImpressionStore) -> VisibleImpressionDelivery {
            VisibleImpressionDelivery(send: { try await transport.send(url: $0) }, retryable: EngagementTransport.isRetryable, sleep: { _ in }, store: store)
        }
        let first = sender(store)
        await first.resumePending(); await first.stop()
        XCTAssertEqual(store.entries.first?.urls, [server.url + "/retry"])
        let restored = VisibleImpressionStore(fileURL: file)
        let second = sender(restored)
        await second.resumePending(); await second.stop()
        XCTAssertEqual(server.recorded.filter { $0.path == "/bad" }.count, 1)
    }

    func testLegacyQueueReservesRejectionMetadataWithinCapacity() throws {
        let fixture = TemporarySDKFixture()
        defer { withExtendedLifetime(fixture) {} }
        let file = fixture.root.appendingPathComponent("visible.json")
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        var entry = VisibleImpressionStore.Entry(id: UUID(), scope: "s", campaignId: "c", contentId: "c", urls: ["bad", "retry"])
        entry.hadRejection = nil
        try JSONEncoder().encode([entry]).write(to: file)
        let store = VisibleImpressionStore(fileURL: file)
        try store.reject(id: entry.id, url: "bad")
        let restored = VisibleImpressionStore(fileURL: file)
        XCTAssertEqual(restored.entries.first?.urls, ["retry"])
        XCTAssertEqual(restored.entries.first?.hadRejection, true)
        XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, VisibleImpressionStore.maximumBytes)
    }

    func testLegacyQueueAtCapacityKeepsPendingURLsOnReadAndRejection() throws {
        let fixture = TemporarySDKFixture()
        defer { withExtendedLifetime(fixture) {} }
        let file = fixture.root.appendingPathComponent("visible.json")
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        var entry = VisibleImpressionStore.Entry(id: UUID(), scope: "s", campaignId: "c", contentId: "",
            urls: ["http://127.0.0.1/bad", "http://127.0.0.1/retry"])
        entry.hadRejection = nil // The released schema has no outcome flag.
        let slack = VisibleImpressionStore.maximumBytes - (try JSONEncoder().encode([entry]).count)
        entry = .init(id: entry.id, scope: entry.scope, campaignId: entry.campaignId,
            contentId: String(repeating: "a", count: slack), urls: entry.urls, createdAt: entry.createdAt,
            hadRejection: nil)
        try JSONEncoder().encode([entry]).write(to: file)
        let store = VisibleImpressionStore(fileURL: file)
        XCTAssertEqual(store.entries.first?.urls, entry.urls)
        XCTAssertEqual(try Data(contentsOf: file).count, VisibleImpressionStore.maximumBytes)
        try store.reject(id: entry.id, url: entry.urls[0])
        let restored = VisibleImpressionStore(fileURL: file)
        XCTAssertEqual(restored.entries.first?.urls, [entry.urls[1]])
        XCTAssertEqual(restored.entries.first?.hadRejection, true)
        XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, VisibleImpressionStore.maximumBytes)
    }
}
