import XCTest
@testable import GravitySDK

final class EventQueueDiagnosticTests: XCTestCase {
    func testReportsSanitizeBeforeSendingAndRespectAttemptBudget() async throws {
        let sent = expectation(description: "sanitized report sent")
        let limiter = ErrorReportLimiter(limit: 1)
        let task = EventQueueDiagnostics.report("event failed: https://user:SECRET@local.test/event?token=SECRET#SECRET",
            limiter: limiter, send: { message in
                XCTAssertTrue(message.contains("local.test/event"))
                XCTAssertFalse(message.contains("SECRET"))
                sent.fulfill()
            })
        XCTAssertNotNil(task)
        await task?.value
        await fulfillment(of: [sent], timeout: 2)
        let refused = EventQueueDiagnostics.report("event dropped: expired", limiter: limiter, send: { _ in
            XCTFail("spent diagnostic budget must prevent another send")
        })
        XCTAssertNil(refused)
    }
}

extension EventQueueDiagnosticTests {
    func testUnpersistedNetworkFailureIsReportedAsFailedNotRejected() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let reported = expectation(description: "unpersisted delivery failed")
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), report: { message in
            if message.contains("event failed (failed)") { reported.fulfill() }
            XCTAssertFalse(message.contains("event failed (rejected)"))
        }, write: { _, _ in throw OfflineQueueError.storageUnavailable }, send: { _ in
            throw URLError(.notConnectedToInternet)
        })
        _ = await queue.submit(body: Data(#"{"user":{},"data":[]}"#.utf8),
            endpoint: "http://localhost/event", generation: queue.generationToken())
        await fulfillment(of: [reported], timeout: 1)
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        await queue.stop()
    }
}
