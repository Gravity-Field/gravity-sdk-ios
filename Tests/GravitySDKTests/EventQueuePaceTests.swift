import XCTest
@testable import GravitySDK

/// Row 19: the deferred sends of one pass start at least 200 ms apart on the queue's monotonic
/// clock, so a backlog goes out at most 5 per second; an online send is never paced. The pace
/// wait is not a pause, and the move to the background or a clear ends it early.
final class EventQueuePaceTests: XCTestCase {
    private var root: URL!
    private var file: URL { root.appendingPathComponent("events.json") }
    private let clocks = TestClocks()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ count: Int) throws {
        let entries = (0..<count).map { OfflineEventQueue.Entry(id: UUID(), createdAt: clocks.wall, body: eventBody("e\($0)")) }
        try JSONEncoder().encode(entries).write(to: file)
    }

    private func queue(_ sender: ScriptedSender,
                       paceSleep: @escaping @Sendable (UInt64) async throws -> Void) -> OfflineEventQueue {
        let clocks = clocks
        return OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) },
            clock: { clocks.mono }, monitorFactory: { nil }, paceSleep: paceSleep,
            send: { try await sender.send($0) })
    }

    func testPaceIntervalIsTwoHundredMilliseconds() {
        XCTAssertEqual(OfflineEventQueue.paceInterval, 0.2)
    }

    func testDeferredSendsArePacedAt200Ms() async throws {
        try write(5)
        let gaps = TestRequestRecorder<UInt64>()
        let clocks = clocks
        let sender = ScriptedSender()
        let q = queue(sender) { nanos in
            gaps.append(nanos)
            clocks.advance(TimeInterval(nanos) / 1e9)
        }
        await q.flush()
        XCTAssertEqual(gaps.values, [200_000_000, 200_000_000, 200_000_000, 200_000_000])
        let sends = await sender.count
        XCTAssertEqual(sends, 5)
        await q.stop()
    }

    func testPaceCountsTimeAlreadySpentOnTheSend() async throws {
        try write(2)
        let gaps = TestRequestRecorder<UInt64>()
        let clocks = clocks
        let q = OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) },
            clock: { clocks.mono }, monitorFactory: { nil },
            paceSleep: { nanos in gaps.append(nanos); clocks.advance(TimeInterval(nanos) / 1e9) },
            send: { _ in clocks.advance(0.15); return .ok() })
        await q.flush()
        XCTAssertEqual(gaps.values, [50_000_000], "a send that took 150 ms leaves 50 ms of the interval")
        await q.stop()
    }

    func testSlowSendsAreNotPacedFurther() async throws {
        try write(3)
        let gaps = TestRequestRecorder<UInt64>()
        let clocks = clocks
        let q = OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) },
            clock: { clocks.mono }, monitorFactory: { nil },
            paceSleep: { nanos in gaps.append(nanos) },
            send: { _ in clocks.advance(0.3); return .ok() })
        await q.flush()
        XCTAssertEqual(gaps.values, [])
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 0)
        await q.stop()
    }

    func testOnlineSendsAreNotPaced() async throws {
        let gaps = TestRequestRecorder<UInt64>()
        let sender = ScriptedSender()
        let q = queue(sender) { gaps.append($0) }
        for name in ["a", "b", "c"] {
            _ = await q.submit(body: eventBody(name), generation: q.generationToken())
        }
        XCTAssertEqual(gaps.values, [])
        let sends = await sender.count
        XCTAssertEqual(sends, 3)
        await q.stop()
    }

    func testPaceWaitIsNotAPauseAndBackgroundEndsIt() async throws {
        try write(3)
        let waiting = TestRequestRecorder<UInt64>()
        let sender = ScriptedSender()
        // A pace wait that only ends when it is cancelled.
        let q = queue(sender) { nanos in
            waiting.append(nanos)
            try await Task.sleep(nanoseconds: endlessPause)
        }
        let flush = Task { await q.flush() }
        await eventually { waiting.values.count == 1 }
        let kind = await q.pauseKindForTests()
        XCTAssertNil(kind, "the pace wait is no pause")
        let timer = await q.hasRetryTimerForTests
        XCTAssertFalse(timer, "the pace wait arms no queue timer")
        await q.setForeground(false)
        await flush.value
        let sends = await sender.count
        XCTAssertEqual(sends, 1, "the move to the background ends the wait and the pass")
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 2)
        await q.stop()
    }

    func testClearEndsPaceWait() async throws {
        try write(3)
        let waiting = TestRequestRecorder<UInt64>()
        let sender = ScriptedSender()
        let q = queue(sender) { nanos in
            waiting.append(nanos)
            try await Task.sleep(nanoseconds: endlessPause)
        }
        let flush = Task { await q.flush() }
        await eventually { waiting.values.count == 1 }
        try await q.clear()
        await flush.value
        let sends = await sender.count
        XCTAssertEqual(sends, 1)
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 0)
        await q.stop()
    }

    /// A pause that begins during the pace wait (here an online 503) stops the pass: the next
    /// queued event is not sent when the wait ends.
    func testPauseStartedDuringPaceWaitStopsThePass() async throws {
        try write(3)
        let waiting = TestRequestRecorder<UInt64>()
        let gate = TestRequestRecorder<Bool>()
        let sender = ScriptedSender([.success(.ok()), .success(.status(503))])
        let q = queue(sender) { nanos in
            waiting.append(nanos)
            while gate.values.isEmpty { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        let flush = Task { await q.flush() }
        await eventually { waiting.values.count == 1 }
        _ = await q.submit(body: eventBody("online"), generation: q.generationToken())
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .server, "control: the online 503 started a server pause")
        gate.append(true)
        await flush.value
        let sends = await sender.count
        XCTAssertEqual(sends, 2, "one queued send and the online one; the pass stopped after the wait")
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 3, "two queued events left and the online one kept")
        await q.stop()
    }

    func testMonotonicClockIsNotBehindUptime() {
        // `systemUptime` stops while the device sleeps; CLOCK_MONOTONIC does not, so it is never behind.
        XCTAssertGreaterThanOrEqual(MonotonicClock.now(), ProcessInfo.processInfo.systemUptime - 1)
    }
}
