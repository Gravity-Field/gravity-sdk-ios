import XCTest
import UIKit
@testable import GravitySDK

/// Retry rule A: separate network and server pauses on the monotonic clock, a budget of
/// 10 attempts and 24 hours per entry, local failures counted like server failures, the online
/// attempt as the first one, and a failure before the send that is no attempt at all.
final class EventRetryRuleTests: XCTestCase {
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

    private func queue(_ sender: ScriptedSender, file: URL? = nil) -> OfflineEventQueue {
        let clocks = clocks
        return OfflineEventQueue(fileURL: file ?? self.file, now: { clocks.wall }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: UInt64.max) }, report: sink.add,
            clock: { clocks.mono }, monitorFactory: { nil }, paceSleep: { _ in }, send: { try await sender.send($0) })
    }

    private func entry(_ name: String = "e", attempts: Int = 0, first: Date? = nil) -> OfflineEventQueue.Entry {
        var value = OfflineEventQueue.Entry(id: UUID(), createdAt: clocks.wall, body: eventBody(name))
        value.attempts = attempts
        value.firstServerFailureAt = first
        return value
    }

    private func write(_ entries: [OfflineEventQueue.Entry]) throws {
        try JSONEncoder().encode(entries).write(to: file)
    }

    private func stored() throws -> [OfflineEventQueue.Entry] {
        try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
    }

    private func waitIdle(_ queue: OfflineEventQueue) async {
        let deadline = Date().addingTimeInterval(10)
        while !(await queue.isIdleForTests()) {
            guard Date() < deadline else { XCTFail("the queue never became idle"); return }
            await Task.yield()
        }
    }

    private var budgetDrops: Int {
        sink.reports.filter { if case .dropped(.retryBudget, _, _, _) = $0 { return true } else { return false } }.count
    }

    // MARK: - Network, server and local failures

    func testNetworkFailureIsNotCountedAndPausesFiveSeconds() async throws {
        try write([entry()])
        let q = queue(ScriptedSender(fallback: .failure(URLError(.notConnectedToInternet))))
        await q.flush()
        XCTAssertEqual(try stored()[0].attempts, 0)
        XCTAssertNil(try stored()[0].firstServerFailureAt)
        let kind = await q.pauseKindForTests()
        let remaining = await q.pauseRemainingForTests()
        XCTAssertEqual(kind, .network)
        XCTAssertEqual(remaining, 5, accuracy: 0.001)
        XCTAssertEqual(sink.reports, [])
        await q.stop()
    }

    func testServerFailureCountsAndStartsBudget() async throws {
        try write([entry()])
        let q = queue(ScriptedSender(fallback: .success(.status(503))))
        await q.flush()
        let value = try stored()[0]
        XCTAssertEqual(value.attempts, 1)
        XCTAssertEqual(value.firstServerFailureAt, clocks.wall)
        let kind = await q.pauseKindForTests()
        let remaining = await q.pauseRemainingForTests()
        XCTAssertEqual(kind, .server)
        XCTAssertEqual(remaining, 5, accuracy: 0.001)
        XCTAssertEqual(sink.reports, [], "a queued server failure is not reported on its own")
        await q.stop()
    }

    func testRetryBudgetNeedsTenAttemptsAndTwentyFourHours() async throws {
        let a = entry("a", attempts: 9, first: clocks.wall.addingTimeInterval(-25 * 3600))
        let b = entry("b", attempts: 15, first: clocks.wall.addingTimeInterval(-23 * 3600))
        try write([a, b])
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let q = queue(sender)
        await q.flush()
        let sends = await sender.count
        XCTAssertEqual(sends, 2, "the drop by the budget sets no pause: the same pass goes on to B (S7)")
        XCTAssertEqual(budgetDrops, 1)
        XCTAssertEqual(sink.reports, [.dropped(.retryBudget, count: 1, errors: ["HTTP 503"])])
        let left = try stored()
        XCTAssertEqual(left.map(\.id), [b.id])
        XCTAssertEqual(left[0].attempts, 16)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .server, "B's failure pauses the queue")
        await q.stop()
    }

    func testLocalErrorCountsLikeServer() async throws {
        try write([entry()])
        let q = queue(ScriptedSender(fallback: .failure(NetworkError.invalidResponse)))
        await q.flush()
        XCTAssertEqual(try stored()[0].attempts, 1)
        XCTAssertEqual(try stored()[0].firstServerFailureAt, clocks.wall)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .server)
        XCTAssertEqual(sink.reports, [.localFailure(type: "NetworkError.invalidResponse")])
        await q.stop()
    }

    /// Carry-forward: an invalid proxy URL is a local failure on the budget, never a wipe.
    func testInvalidProxyUrlKeepsEntryOnLocalBudget() async throws {
        try write([entry()])
        let sender = ScriptedSender(fallback: .failure(NetworkError.invalidURL("not a url")))
        let q = queue(sender)
        for _ in 0..<3 { await q.flush() }
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 1)
        XCTAssertEqual(try stored()[0].attempts, 3)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .server)
        XCTAssertEqual(sink.reports, Array(repeating: .localFailure(type: "NetworkError.invalidURL"), count: 3))
        await q.stop()
    }

    func testRejectedDropsOnlyThatEntry() async throws {
        try write([entry("a"), entry("b")])
        let sender = ScriptedSender([.success(.status(400))], fallback: .success(.ok()))
        let q = queue(sender)
        await q.flush()
        let sends = await sender.count
        let pending = await q.pendingCount()
        XCTAssertEqual(sends, 2)
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(sink.reports, [.dropped(.rejected, count: 1, status: 400, errors: ["HTTP 400"])])
        let kind = await q.pauseKindForTests()
        XCTAssertNil(kind)
        await q.stop()
    }

    func testTlsFailureIsNetworkWithOneWarning() async throws {
        try write([entry()])
        let q = queue(ScriptedSender(fallback: .failure(URLError(.serverCertificateUntrusted))))
        await q.flush()
        await q.flush()
        XCTAssertEqual(try stored()[0].attempts, 0)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .network)
        // The repository's limiter makes these one wire report (task 4).
        XCTAssertEqual(sink.reports, [.tls, .tls])
        await q.stop()
    }

    func testNetworkFailuresDoNotConsumeBudgetAndBudgetDropUnblocksNextEvent() async throws {
        let a = entry("a", attempts: 8, first: clocks.wall.addingTimeInterval(-25 * 3600))
        try write([a, entry("b")])
        let sender = ScriptedSender([.failure(URLError(.notConnectedToInternet)), .failure(URLError(.timedOut)),
                                     .failure(URLError(.networkConnectionLost)), .success(.status(503)),
                                     .success(.status(503))], fallback: .success(.ok()))
        let q = queue(sender)
        for _ in 0..<3 { await q.flush() }
        XCTAssertEqual(try stored().map(\.attempts), [8, 0], "network failures are not counted")
        await q.flush()
        XCTAssertEqual(try stored().map(\.attempts), [9, 0])
        await q.flush()
        let sends = await sender.count
        let pending = await q.pendingCount()
        XCTAssertEqual(sends, 6, "the tenth attempt drops A and the same pass delivers B")
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(sink.reports, [.dropped(.retryBudget, count: 1, errors: ["HTTP 503"])])
        await q.stop()
    }

    func testServerPauseIsQueueWideAndDeliveryRestartsTheLadder() async throws {
        try write((0..<50).map { entry("e\($0)") })
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let q = queue(sender)
        await q.start()
        await q.start()
        await q.start()
        let duringPause = await sender.count
        XCTAssertEqual(duringPause, 1, "the other ready entries share the head's server pause")
        clocks.advance(5)
        await q.start()
        let second = await sender.count
        let remaining = await q.pauseRemainingForTests()
        XCTAssertEqual(second, 2)
        XCTAssertEqual(remaining, 15, accuracy: 0.001)
        await sender.setFallback(.success(.ok()))
        clocks.advance(15)
        await q.start()
        let delivered = await sender.count
        XCTAssertEqual(delivered, 52, "two failed head requests then all 50 entries, in order")
        await sender.setFallback(.success(.status(503)))
        _ = await q.submit(body: eventBody("late"), generation: q.generationToken())
        let restarted = await q.pauseRemainingForTests()
        XCTAssertEqual(restarted, 5, accuracy: 0.001, "a delivery from the queue restarts the server ladder")
        await q.stop()
    }

    func testServerAnswerReplacesLongerNetworkPauseTimer() async throws {
        let sleeps = TestRequestRecorder<UInt64>()
        let clocks = clocks
        let sender = ScriptedSender(fallback: .failure(URLError(.notConnectedToInternet)))
        try write([entry("a")])
        let q = OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 }, retrySleep: { nanos in
                sleeps.append(nanos)
                try await Task.sleep(nanoseconds: UInt64.max)
            }, report: sink.add, clock: { clocks.mono }, monitorFactory: { nil }, send: { try await sender.send($0) })
        await q.start()
        for _ in 0..<3 { await q.flush() }
        await eventually("the fourth network failure waits 2 min") { sleeps.values.last == 120_000_000_000 }
        await sender.setFallback(.success(.status(503)))
        _ = await q.submit(body: eventBody("b"), generation: q.generationToken())
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .server)
        await eventually("the server answer re-arms the timer for its shorter pause") { sleeps.values.last == 5_000_000_000 }
        await q.stop()
    }

    // MARK: - Signals that end a pause

    func testSuccessAndNetworkSignalDoNotEndServerPause() async throws {
        try write([entry()])
        let sender = ScriptedSender([.success(.status(503))], fallback: .success(.ok()))
        let q = queue(sender)
        await q.start()
        await waitIdle(q)
        let first = await sender.count
        XCTAssertEqual(first, 1)
        NotificationCenter.default.post(name: .gravitySDKRequestSucceeded, object: nil)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await q.requestSucceeded()
        await waitIdle(q)
        clocks.advance(4)
        await q.start()
        let during = await sender.count
        XCTAssertEqual(during, 1, "a success, the foreground and the network path end a network pause only")
        clocks.advance(1)
        await q.start() // the timer's wake-up
        let after = await sender.count
        XCTAssertEqual(after, 2)
        await q.stop()
    }

    func testRequestSucceededEndsNetworkPause() async throws {
        try write([entry()])
        let sender = ScriptedSender([.failure(URLError(.timedOut))], fallback: .success(.ok()))
        let q = queue(sender)
        await q.start()
        await waitIdle(q)
        await q.requestSucceeded()
        let sends = await sender.count
        let pending = await q.pendingCount()
        XCTAssertEqual(sends, 2)
        XCTAssertEqual(pending, 0)
        await q.stop()
    }

    func testFlushLiftsServerPauseAndKeepsItsStep() async throws {
        try write([entry()])
        let q = queue(ScriptedSender(fallback: .success(.status(503))))
        await q.flush()
        await q.flush()
        let remaining = await q.pauseRemainingForTests()
        XCTAssertEqual(remaining, 15, accuracy: 0.001)
        XCTAssertEqual(try stored()[0].attempts, 2)
        await q.stop()
    }

    func testCancelledDeferredSendIsNoAttemptAndPausesForTheNetwork() async throws {
        try write([entry()])
        let started = expectation(description: "deferred send started")
        let clocks = clocks
        let q = OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: UInt64.max) }, report: sink.add,
            clock: { clocks.mono }, monitorFactory: { nil }, send: { _ in
                started.fulfill()
                try await Task.sleep(nanoseconds: 30_000_000_000)
                return .ok()
            })
        let flush = Task { await q.flush() }
        await fulfillment(of: [started], timeout: 5)
        await q.stop()
        await flush.value
        XCTAssertEqual(try stored()[0].attempts, 0)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .network)
        XCTAssertEqual(sink.reports, [])
    }

    // MARK: - The online attempt (decision 8)

    func testOnlineServerFailureIsFirstAttemptWithoutImmediateDrain() async throws {
        try write([entry("queued")])
        let sender = ScriptedSender([.failure(URLError(.notConnectedToInternet))], fallback: .success(.status(503)))
        let q = queue(sender)
        await q.start()
        await waitIdle(q)
        let paused = await q.pauseKindForTests()
        XCTAssertEqual(paused, .network, "setup: a network pause runs when the online event fails")
        _ = await q.submit(body: eventBody(), generation: q.generationToken())
        let sends = await sender.count
        XCTAssertEqual(sends, 2)
        let values = try stored()
        XCTAssertEqual(values.map(\.attempts), [0, 1])
        XCTAssertEqual(values[1].firstServerFailureAt, clocks.wall)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .server, "the server answer replaces the network pause")
        await waitIdle(q)
        let later = await sender.count
        XCTAssertEqual(later, 2, "no pass right after the online failure")
        await q.stop()
    }

    /// Restarting a stopped queue (key A, then B, then A again) sees its first satisfied path as
    /// a recovery: `stop()` forgets the path state.
    func testRestartedQueueTakesItsFirstSatisfiedPathAsRecovery() async throws {
        try write([entry()])
        let sender = ScriptedSender([.failure(URLError(.notConnectedToInternet))], fallback: .success(.ok()))
        let q = queue(sender)
        await q.networkPathChangedForTests(true) // the first monitor saw the network up
        await q.start()
        await waitIdle(q)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .network)
        await q.stop()
        await q.start()
        await q.networkPathChangedForTests(true)
        await waitIdle(q)
        let sends = await sender.count
        let pending = await q.pendingCount()
        XCTAssertEqual(sends, 2, "the restarted queue's first satisfied path ends the network pause")
        XCTAssertEqual(pending, 0)
        await q.stop()
    }

    func testOnlyDiskErrorsBeforeTheSendAreStorageFailures() async throws {
        let causes: [(Error, [QueueReport])] = [
            (NSError(domain: NSCocoaErrorDomain, code: 3840), []),
            (POSIXError(.ECONNREFUSED), []),
            (POSIXError(.ENOSPC), [.storageFailure(.write, type: "POSIXError")]),
            (OfflineQueueError.storageUnavailable, [.storageFailure(.write, type: "OfflineQueueError")]),
        ]
        for (cause, expected) in causes {
            let sink = QueueReportSink()
            try write([entry()])
            let clocks = clocks
            let q = OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 },
                retrySleep: { _ in try await Task.sleep(nanoseconds: UInt64.max) }, report: sink.add,
                clock: { clocks.mono }, monitorFactory: { nil }, send: { _ in throw EventNotSent(cause: cause) })
            await q.flush()
            XCTAssertEqual(sink.reports, expected, "\(cause)")
            XCTAssertEqual(try stored()[0].attempts, 0)
            await q.stop()
        }
    }

    func testOnlineServerFailureReportsOneIncident() async throws {
        let sender = ScriptedSender([.success(.status(503)), .success(.status(503))], fallback: .success(.ok()))
        let q = queue(sender)
        _ = await q.submit(body: eventBody("a"), generation: q.generationToken())
        _ = await q.submit(body: eventBody("b"), generation: q.generationToken())
        XCTAssertEqual(sink.reports, [.serverIncident(status: 503, retryAfter: nil)])
        clocks.advance(5)
        await q.flush()
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 0, "a delivery from the queue ends the incident")
        await sender.setFallback(.success(.status(503)))
        _ = await q.submit(body: eventBody("c"), generation: q.generationToken())
        XCTAssertEqual(sink.reports, [.serverIncident(status: 503, retryAfter: nil), .serverIncident(status: 503, retryAfter: nil)])
        await q.stop()
    }

    func testOnlineSuccessDoesNotRestartServerLadder() async throws {
        try write([entry("a")])
        let sender = ScriptedSender([.success(.status(503)), .success(.ok())], fallback: .success(.status(503)))
        let q = queue(sender)
        await q.flush()
        _ = await q.submit(body: eventBody("b"), generation: q.generationToken())
        await q.flush()
        let remaining = await q.pauseRemainingForTests()
        XCTAssertEqual(remaining, 15, accuracy: 0.001, "an online 2xx only removes its entry (S10)")
        await q.stop()
    }

    func testOnlineNetworkFailurePausesOnlyWithoutAnotherPause() async throws {
        try write([entry("a")])
        let sender = ScriptedSender([.success(.status(503))], fallback: .failure(URLError(.notConnectedToInternet)))
        let q = queue(sender)
        await q.flush()
        _ = await q.submit(body: eventBody("b"), generation: q.generationToken())
        let kind = await q.pauseKindForTests()
        let remaining = await q.pauseRemainingForTests()
        XCTAssertEqual(kind, .server, "an online network failure does not replace a server pause")
        XCTAssertEqual(remaining, 5, accuracy: 0.001)
        XCTAssertEqual(try stored().map(\.attempts), [1, 0])

        let fresh = queue(ScriptedSender(fallback: .failure(URLError(.notConnectedToInternet))),
                          file: root.appendingPathComponent("fresh/events.json"))
        _ = await fresh.submit(body: eventBody("c"), generation: fresh.generationToken())
        let freshKind = await fresh.pauseKindForTests()
        XCTAssertEqual(freshKind, .network)
        await q.stop()
        await fresh.stop()
    }

    // MARK: - A failure before the send (row 17)

    func testPreSendFailureIsNotAnAttempt() async throws {
        try write([entry()])
        let q = queue(ScriptedSender(fallback: .failure(EventNotSent(cause: CocoaError(.fileWriteNoPermission)))))
        await q.flush()
        await q.flush()
        XCTAssertEqual(try stored()[0].attempts, 0)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .network)
        XCTAssertEqual(sink.reports, [.storageFailure(.write, type: "CocoaError")],
                       "a disk failure before the send is reported once (S3), not as a delivery failure")
        await q.stop()
    }

    func testPreSendFailureWithoutDiskCauseIsSilent() async throws {
        try write([entry()])
        let q = queue(ScriptedSender(fallback: .failure(EventNotSent(cause: NetworkError.invalidResponse))))
        await q.flush()
        XCTAssertEqual(try stored()[0].attempts, 0)
        XCTAssertEqual(sink.reports, [])
        await q.stop()
    }

    // MARK: - Wall clock

    func testWallClockMovedBackDoesNotShortenRetryBudget() async throws {
        let w = clocks.wall
        try write([entry(attempts: 9, first: w)])
        clocks.wall = w.addingTimeInterval(-86_400)
        let q = queue(ScriptedSender(fallback: .success(.status(503))))
        await q.flush()
        let left = try stored()
        XCTAssertEqual(left.count, 1)
        XCTAssertEqual(left[0].attempts, 10)
        XCTAssertEqual(left[0].firstServerFailureAt, w.addingTimeInterval(-86_400))
        XCTAssertEqual(budgetDrops, 0)
        await q.stop()
    }

    func testImplausibleClockDoesNotStartBudget() async throws {
        let plausible = clocks.wall
        clocks.wall = Date(timeIntervalSince1970: 300)
        try write([entry()])
        let q = queue(ScriptedSender(fallback: .success(.status(503))))
        await q.flush()
        XCTAssertEqual(try stored()[0].attempts, 1)
        XCTAssertNil(try stored()[0].firstServerFailureAt)
        await q.stop()

        try write([entry(attempts: 12, first: Date(timeIntervalSince1970: 300))])
        clocks.wall = plausible
        let synced = queue(ScriptedSender(fallback: .success(.status(503))))
        await synced.flush()
        let left = try stored()
        XCTAssertEqual(left.count, 1, "a first failure stamped before the clock was set does not spend the budget")
        XCTAssertEqual(left[0].attempts, 13)
        XCTAssertEqual(left[0].firstServerFailureAt, plausible)
        XCTAssertEqual(budgetDrops, 0)
        await synced.stop()
    }

    func testImplausibleClockNeverDropsByBudget() async throws {
        clocks.wall = Date(timeIntervalSince1970: 300)
        try write([entry(attempts: 40, first: Date(timeIntervalSince1970: 1))])
        let q = queue(ScriptedSender(fallback: .success(.status(503))))
        await q.flush()
        XCTAssertEqual(try stored()[0].attempts, 41)
        XCTAssertEqual(try stored()[0].firstServerFailureAt, Date(timeIntervalSince1970: 1), "not touched while the clock is unset")
        XCTAssertEqual(budgetDrops, 0)
        await q.stop()
    }

    // MARK: - Storage

    func testRetiredFieldsOfOldEntriesAreIgnored() async throws {
        let raw: [[String: Any]] = [[
            "id": UUID().uuidString, "createdAt": clocks.wall.timeIntervalSinceReferenceDate,
            "body": eventBody().base64EncodedString(), "attempts": 2, "serverAttempts": 4,
            "retryAt": clocks.wall.addingTimeInterval(900).timeIntervalSinceReferenceDate,
            "networkFailure": true, "queuePause": true,
        ]]
        try JSONSerialization.data(withJSONObject: raw).write(to: file)
        let sender = ScriptedSender()
        let q = queue(sender)
        await q.start()
        await waitIdle(q)
        let sends = await sender.count
        XCTAssertEqual(sends, 1, "a stored retry time is no pause any more: pauses live in memory")
        await q.stop()
    }
}
