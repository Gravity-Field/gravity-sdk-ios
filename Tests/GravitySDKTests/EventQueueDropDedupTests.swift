import XCTest
@testable import GravitySDK

final class EventQueueDropDedupTests: XCTestCase {
    func testDropReportsDeduplicateAcrossDifferentEntryIDs() async throws {
        let body = Data(#"{"user":{"custom":"drop-user"},"data":[]}"#.utf8)
        for reason in ["overflow", "expired or overflow", "server attempt limit"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appendingPathComponent("events.json")
            let clock = TestRequestRecorder<Date>()
            let initial = Date(timeIntervalSince1970: 1_000_000)
            clock.append(initial)
            let drops = TestRequestRecorder<String>()
            let delivered = TestRequestRecorder<String>()
            let limiter = ErrorReportLimiter(limit: 20)
            var ids = Set<UUID>()
            if reason == "server attempt limit" {
                let entries = (0..<3).map { _ -> OfflineEventQueue.Entry in
                    var entry = OfflineEventQueue.Entry(id: UUID(), createdAt: initial, endpoint: "http://localhost/event", body: body)
                    entry.serverAttempts = 4
                    ids.insert(entry.id)
                    return entry
                }
                try JSONEncoder().encode(entries).write(to: file)
            }
            let queue = OfflineEventQueue(fileURL: file,
                settings: { OfflineQueueSettings(maxEntries: reason == "overflow" ? 1 : 10, maxAge: 1) },
                now: { clock.values.last! }, report: { message in
                    guard message.hasPrefix("event dropped:") else { return }
                    drops.append(message)
                    if let permit = limiter.begin(message: message, stacktrace: "") {
                        delivered.append(message)
                        limiter.complete(permit, delivered: true)
                    }
                }, send: { _ in throw NetworkError.httpError(statusCode: 503) })
            if reason == "server attempt limit" {
                await queue.flush()
            } else {
                for _ in 0..<(reason == "overflow" ? 4 : 3) {
                    let entry = await queue.reserve(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
                    ids.insert(try XCTUnwrap(entry).entry.id)
                }
                if reason == "expired or overflow" {
                    clock.append(initial.addingTimeInterval(2))
                    let remaining = await queue.pendingCount()
                    XCTAssertEqual(remaining, 0)
                }
            }
            XCTAssertGreaterThanOrEqual(ids.count, 3)
            XCTAssertEqual(drops.values.count, 3, reason)
            XCTAssertEqual(Set(drops.values), ["event dropped: " + reason])
            XCTAssertEqual(delivered.values.count, 1, "Different UUIDs must share the successful-report dedup window: \(reason)")
            await queue.stop()
        }
    }
}
