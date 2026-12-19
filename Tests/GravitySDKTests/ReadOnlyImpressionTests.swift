import XCTest
@testable import GravitySDK

final class ReadOnlyImpressionTests: XCTestCase {
    private func run(_ urls: [String], mixed: Bool = false) async throws {
        let fixture = TemporarySDKFixture()
        let directory = fixture.root.appendingPathComponent("readonly")
        let file = directory.appendingPathComponent("queue.json")
        let store = VisibleImpressionStore(fileURL: file)
        try store.insert(.init(id: UUID(), scope: "s", campaignId: "c", contentId: "content", urls: urls))
        let sends = TestRequestRecorder<String>(), discarded = TestRequestRecorder<String>()
        let delivery = VisibleImpressionDelivery(send: { url in
            sends.append(url)
            if url != "ok" { throw NetworkError.httpError(statusCode: 400, method: "GET", url: url) }
        }, retryable: EngagementTransport.isRetryable, sleep: { _ in }, store: store,
            discarded: { discarded.append($0.contentId) })
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            withExtendedLifetime(fixture) {}
        }
        XCTAssertThrowsError(try Data().write(to: directory.appendingPathComponent("probe")))
        await delivery.resumePending()
        await delivery.resumePending()
        XCTAssertEqual(sends.values, urls)
        XCTAssertEqual(store.protects(scope: "s", campaignId: "c"), mixed)
        XCTAssertEqual(discarded.values, mixed ? [] : ["content"])
        if !mixed { XCTAssertTrue(store.entries.isEmpty) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        await delivery.resumePending()
        await delivery.stop()
        XCTAssertEqual(sends.values, urls, "A successful URL must never be sent again during persistence recovery")
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertFalse(store.protects(scope: "s", campaignId: "c"))
    }
    func testSingleRejectedURLReleasesProtectionOnReadOnlyDisk() async throws { try await run(["bad"]) }
    func testAllRejectedURLsReleaseProtectionOnReadOnlyDisk() async throws { try await run(["bad1", "bad2"]) }
    func testMixedResultsNeverResendDeliveredURLOnReadOnlyDisk() async throws { try await run(["ok", "bad"], mixed: true) }
}
