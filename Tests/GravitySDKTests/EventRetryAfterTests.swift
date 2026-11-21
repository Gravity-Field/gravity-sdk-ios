import XCTest
@testable import GravitySDK

/// Row 4 and decision 4: a 429/503 with `Retry-After` waits exactly that long, counts no attempt,
/// gives one warning per incident, and a host flush does not cut it short.
final class EventRetryAfterTests: XCTestCase {
    private var root: URL!
    private var file: URL { root.appendingPathComponent("events.json") }
    private let clocks = TestClocks()
    private let sink = QueueReportSink()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ReportOnceFlag.configuration.resetForTests()
    }

    override func tearDownWithError() throws {
        ReportOnceFlag.configuration.resetForTests()
        try? FileManager.default.removeItem(at: root)
    }

    private func queue(_ sender: ScriptedSender) -> OfflineEventQueue {
        let clocks = clocks
        return OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: UInt64.max) }, report: sink.add,
            clock: { clocks.mono }, monitorFactory: { nil }, send: { try await sender.send($0) })
    }

    private func write(_ names: [String]) throws {
        let entries = names.map { OfflineEventQueue.Entry(id: UUID(), createdAt: clocks.wall, body: eventBody($0)) }
        try JSONEncoder().encode(entries).write(to: file)
    }

    private func stored() throws -> [OfflineEventQueue.Entry] {
        try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
    }

    func testRetryAfterWaitsExactlyAndCountsNothing() async throws {
        try write(["a", "b"])
        let sender = ScriptedSender([.success(.status(503, retryAfter: "120"))], fallback: .success(.ok()))
        let q = queue(sender)
        await q.flush()
        let sends = await sender.count
        XCTAssertEqual(sends, 1, "the whole queue waits")
        XCTAssertEqual(try stored().map(\.attempts), [0, 0])
        XCTAssertNil(try stored()[0].firstServerFailureAt)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .retryAfter)
        let remaining = await q.pauseRemainingForTests()
        XCTAssertEqual(remaining, 120, accuracy: 0.001, "no jitter and no ladder")
        XCTAssertEqual(sink.reports, [.serverIncident(status: 503, retryAfter: 120)])
        await q.stop()
    }

    func testFlushDoesNotBypassRetryAfter() async throws {
        try write(["a"])
        let sender = ScriptedSender([.success(.status(429, retryAfter: "120"))], fallback: .success(.ok()))
        let q = queue(sender)
        await q.start()
        await q.flush()
        let before = await sender.count
        XCTAssertEqual(before, 1)
        await q.flush()
        let during = await sender.count
        XCTAssertEqual(during, 1, "flush respects Retry-After")
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .retryAfter)
        clocks.advance(119)
        await q.start()
        let early = await sender.count
        XCTAssertEqual(early, 1)
        clocks.advance(1)
        await q.start() // the timer's wake-up
        let after = await sender.count
        let pending = await q.pendingCount()
        XCTAssertEqual(after, 2)
        XCTAssertEqual(pending, 0)
        await q.stop()
    }

    func testRetryAfterIncidentIsReportedOncePerIncident() async throws {
        try write(["a"])
        let sender = ScriptedSender([.success(.status(503, retryAfter: "10")), .success(.status(503, retryAfter: "20"))],
                                    fallback: .success(.ok()))
        let q = queue(sender)
        await q.start()
        clocks.advance(10)
        await q.start()
        let sends = await sender.count
        XCTAssertEqual(sends, 2)
        XCTAssertEqual(sink.reports, [.serverIncident(status: 503, retryAfter: 10)], "one warning per incident")
        clocks.advance(20)
        await q.start()
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 0)
        await sender.setFallback(.success(.status(503, retryAfter: "30")))
        _ = await q.submit(body: eventBody("b"), generation: q.generationToken())
        XCTAssertEqual(sink.reports, [.serverIncident(status: 503, retryAfter: 10), .serverIncident(status: 503, retryAfter: 30)],
                       "a delivery from the queue ended the incident")
        await q.stop()
    }

    func testOnlineRetryAfterStaysQueuedWithoutAttempt() async throws {
        let sender = ScriptedSender([.success(.status(429, retryAfter: "60"))], fallback: .success(.ok()))
        let q = queue(sender)
        _ = await q.submit(body: eventBody("online"), generation: q.generationToken())
        XCTAssertEqual(try stored().map(\.attempts), [0], "Retry-After is not an attempt, online either")
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .retryAfter)
        XCTAssertEqual(sink.reports, [.serverIncident(status: 429, retryAfter: 60)])
        await q.stop()
    }

    // MARK: - S11: a server answer under a longer pause of another kind

    func testOnlineServerFailureUnderLongerRetryAfterIsSilentAndKeepsThePause() async throws {
        try write(["a"])
        let sender = ScriptedSender([.success(.status(503, retryAfter: "600")), .success(.status(503))],
                                    fallback: .success(.ok()))
        let q = queue(sender)
        await q.flush()
        XCTAssertEqual(sink.reports, [.serverIncident(status: 503, retryAfter: 600)])
        _ = await q.submit(body: eventBody("online"), generation: q.generationToken())
        let kind = await q.pauseKindForTests()
        let remaining = await q.pauseRemainingForTests()
        XCTAssertEqual(kind, .retryAfter)
        XCTAssertEqual(remaining, 600, accuracy: 0.001, "a 5 s server pause does not shorten Retry-After")
        XCTAssertEqual(sink.reports, [.serverIncident(status: 503, retryAfter: 600)],
                       "no server warning while Retry-After masks the server pause")
        XCTAssertEqual(try stored().map(\.attempts), [0, 1], "the online 5xx is still the entry's first attempt")
        await q.stop()
    }

    func testOnlineServerFailureUnderConfigurationPauseIsSilentAndKeepsThePause() async throws {
        try write(["a"])
        let sender = ScriptedSender([.success(.status(401)), .success(.status(503))], fallback: .success(.ok()))
        let q = queue(sender)
        await q.flush()
        XCTAssertEqual(sink.reports, [.configurationPause(status: 401)])
        _ = await q.submit(body: eventBody("online"), generation: q.generationToken())
        let kind = await q.pauseKindForTests()
        let remaining = await q.pauseRemainingForTests()
        XCTAssertEqual(kind, .configuration)
        XCTAssertEqual(remaining, 60, accuracy: 0.001)
        XCTAssertEqual(sink.reports, [.configurationPause(status: 401)])
        await q.stop()
    }
}
