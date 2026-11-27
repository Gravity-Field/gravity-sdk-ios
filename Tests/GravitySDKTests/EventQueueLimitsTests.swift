import XCTest
@testable import GravitySDK

/// Rows 12, 20 and 21: a body over 64 KB never reaches the disk, a failed write gets one online
/// attempt and one more write, and a failed removal after delivery is one warning without a resend.
final class EventQueueLimitsTests: XCTestCase {
    private var root: URL!
    private var file: URL { root.appendingPathComponent("events.json") }
    private var clocks: TestClocks!
    private var sink: QueueReportSink!
    private var disk: LimitsDisk!
    private var config: OfflineQueueConfiguration!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        clocks = TestClocks()
        sink = QueueReportSink()
        disk = LimitsDisk()
        config = OfflineQueueConfiguration()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeQueue(_ send: @escaping OfflineEventQueue.Sender) -> OfflineEventQueue {
        let clocks = clocks!, disk = disk!, config = config!
        return OfflineEventQueue(fileURL: file, settings: { config.value }, now: { clocks.wall }, jitter: { 0.5 },
            report: sink.add, clock: { clocks.mono }, monitorFactory: { nil },
            write: { try disk.write($0, to: $1) }, send: send)
    }

    private func makeQueue(_ sender: ScriptedSender) -> OfflineEventQueue {
        makeQueue { try await sender.send($0) }
    }

    private func stored() throws -> [OfflineEventQueue.Entry] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
    }

    private var storageFailures: [QueueReport] {
        sink.reports.filter { if case .storageFailure = $0 { return true }; return false }
    }

    private var incidents: [QueueReport] {
        sink.reports.filter { if case .serverIncident = $0 { return true }; return false }
    }

    private var tooLarge: Int { sink.reports.filter { $0 == .bodyTooLarge }.count }

    /// A JSON object `{"user":{},"data":"…"}` of exactly `bytes` UTF-8 bytes, filled with `fill`
    /// and padded with `x` when `fill` does not divide the room left.
    private func body(bytes: Int, fill: Character = "x") -> Data {
        let frame = #"{"user":{},"data":""}"#.utf8.count
        let width = String(fill).utf8.count
        let room = bytes - frame
        let text = String(repeating: fill, count: room / width) + String(repeating: "x", count: room % width)
        let data = Data(#"{"user":{},"data":"\#(text)"}"#.utf8)
        precondition(data.count == bytes)
        return data
    }

    /// The same body bound to a 64-character uid: binding makes it longer.
    private func bound(_ data: Data) -> Data {
        let uid = String(repeating: "u", count: 64)
        let text = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: #"{"user":{}"#, with: #"{"user":{"uid":"\#(uid)"}"#)
        return Data(text.utf8)
    }

    // MARK: - Row 12: 64 KB

    func testTheLimitIs64KB() {
        XCTAssertEqual(OfflineEventQueue.maxPersistedBodyBytes, 65_536)
    }

    func testBodyOver64KBIsSentOnlineWithoutDisk() async throws {
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = makeQueue(sender)
        _ = await queue.submit(body: body(bytes: 65_537), generation: queue.generationToken())
        _ = await queue.submit(body: body(bytes: 65_537, fill: "y"), generation: queue.generationToken())
        let sends = await sender.count
        XCTAssertEqual(sends, 2, "one online attempt each")
        XCTAssertEqual(disk.writes, 0, "nothing is written")
        XCTAssertEqual(try stored(), [])
        XCTAssertEqual(tooLarge, 2, "each oversized body reaches the repository's report limiter")
        let kind = await queue.pauseKindForTests()
        XCTAssertNil(kind, "nothing is paused without the queue")
        await queue.flush()
        let afterFlush = await sender.count
        XCTAssertEqual(afterFlush, 2, "no retry")
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        await queue.stop()
    }

    func testBodyOver64KBDeliveredReturnsTheAnswer() async throws {
        let queue = makeQueue(ScriptedSender(fallback: .success(.ok(#"{"ok":1}"#))))
        let answer = await queue.submit(body: body(bytes: 70_000), generation: queue.generationToken())
        XCTAssertEqual(answer, Data(#"{"ok":1}"#.utf8))
        XCTAssertEqual(disk.writes, 0)
        XCTAssertEqual(sink.reports, [.bodyTooLarge])
        await queue.stop()
    }

    func testBodyAtLimitIsPersisted() async throws {
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = makeQueue(sender)
        let exact = body(bytes: 65_536)
        _ = await queue.submit(body: exact, generation: queue.generationToken())
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 1)
        XCTAssertEqual(try stored().map(\.body), [exact])
        XCTAssertEqual(try stored().first?.attempts, 1)
        XCTAssertEqual(tooLarge, 0)
        await queue.stop()
    }

    /// The limit is in UTF-8 bytes, not characters: Cyrillic letters take two bytes each.
    func testCyrillicBodyIsMeasuredInUTF8Bytes() async throws {
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = makeQueue(sender)
        let over = body(bytes: 65_537, fill: "я")
        XCTAssertLessThan(String(decoding: over, as: UTF8.self).count, 65_536)
        _ = await queue.submit(body: over, generation: queue.generationToken())
        XCTAssertEqual(disk.writes, 0)
        XCTAssertEqual(tooLarge, 1)

        let exact = body(bytes: 65_536, fill: "я")
        _ = await queue.submit(body: exact, generation: queue.generationToken())
        XCTAssertEqual(try stored().map(\.body), [exact])
        XCTAssertEqual(tooLarge, 1)
        let sends = await sender.count
        XCTAssertEqual(sends, 2)
        await queue.stop()
    }

    /// Binding the user online makes a body at the limit too large: it goes out bound, while the
    /// disk keeps the original that fitted, with the online attempt counted.
    func testOnlineBindingThatOutgrowsTheLimitIsSentButNotStored() async throws {
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = makeQueue(sender)
        let original = body(bytes: 65_536)
        let online = bound(original)
        let reserved = await queue.reserve(body: original, generation: queue.generationToken())
        let held = try XCTUnwrap(reserved)
        XCTAssertTrue(held.persisted)
        _ = await queue.sendReserved(held, body: online)
        await queue.release(held)
        let bodies = await sender.bodies
        XCTAssertEqual(bodies, [online], "sent as bound")
        XCTAssertEqual(try stored().map(\.body), [original], "the disk keeps the original")
        XCTAssertEqual(try stored().first?.attempts, 1)
        XCTAssertFalse(disk.everWrote(online))
        XCTAssertEqual(tooLarge, 0)
        await queue.stop()
    }

    /// The same on replay: the queue sends the bound body and keeps the original on disk.
    func testReplayBindingThatOutgrowsTheLimitIsSentButNotStored() async throws {
        let original = body(bytes: 65_536)
        let replayed = bound(original)
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let box = QueueBox()
        let queue = makeQueue { entry in
            guard box.binds, let queue = box.queue else { return try await sender.send(entry) }
            // What `sendDeferredEvent` does: bind the user, then send the resolved entry.
            let resolved = try await queue.resolveBody(id: entry.id, body: self.bound(entry.body),
                                                       generation: queue.generationToken())
            return try await sender.send(try XCTUnwrap(resolved))
        }
        box.queue = queue
        _ = await queue.submit(body: original, generation: queue.generationToken())
        box.binds = true
        await queue.flush()
        let bodies = await sender.bodies
        XCTAssertEqual(bodies, [original, replayed])
        XCTAssertEqual(try stored().map(\.body), [original])
        XCTAssertEqual(try stored().first?.attempts, 2)
        XCTAssertFalse(disk.everWrote(replayed))
        await queue.stop()
    }

    // MARK: - Row 20: a failed write

    func testFailedWriteGetsOnlineAttemptThenOneMoreWrite() async throws {
        disk.failNext = 1
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = makeQueue(sender)
        let event = eventBody("a")
        _ = await queue.submit(body: event, generation: queue.generationToken())
        let sends = await sender.count
        XCTAssertEqual(sends, 1)
        let entry = try XCTUnwrap(try stored().first)
        XCTAssertEqual(entry.body, event)
        XCTAssertEqual(entry.attempts, 1, "the online 503 is the entry's first attempt")
        XCTAssertEqual(entry.firstServerFailureAt, clocks.wall)
        let kind = await queue.pauseKindForTests()
        XCTAssertEqual(kind, .server)
        XCTAssertEqual(storageFailures, [.storageFailure(.write, type: "CocoaError")])
        XCTAssertEqual(incidents, [.serverIncident(status: 503, retryAfter: nil)], "the online 503 is reported once")

        await sender.setFallback(.success(.ok()))
        await queue.flush()
        let afterFlush = await sender.count
        XCTAssertEqual(afterFlush, 2, "the second write made it durable")
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        await queue.stop()
    }

    func testFailedWriteAndDeliveredDoesNotWriteAgain() async throws {
        disk.failNext = 1
        let queue = makeQueue(ScriptedSender(fallback: .success(.ok())))
        _ = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        XCTAssertEqual(disk.writes, 1)
        XCTAssertEqual(try stored(), [])
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        await queue.stop()
    }

    func testFailedWriteAndRejectedIsNotWritten() async throws {
        disk.failNext = 1
        let queue = makeQueue(ScriptedSender(fallback: .success(.status(400))))
        _ = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        XCTAssertEqual(disk.writes, 1)
        XCTAssertEqual(try stored(), [])
        XCTAssertEqual(sink.reports.filter { if case .dropped = $0 { return true }; return false },
                       [.dropped(.rejected, count: 1, status: 400, errors: ["HTTP 400"])])
        await queue.stop()
    }

    func testFailedWriteThenNetworkFailureIsWrittenWithoutAnAttempt() async throws {
        disk.failNext = 1
        let queue = makeQueue(ScriptedSender(fallback: .failure(URLError(.notConnectedToInternet))))
        _ = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        let entry = try XCTUnwrap(try stored().first)
        XCTAssertEqual(entry.attempts, 0)
        XCTAssertNil(entry.firstServerFailureAt)
        let kind = await queue.pauseKindForTests()
        XCTAssertEqual(kind, .network)
        XCTAssertEqual(incidents, [])
        await queue.stop()
    }

    func testFailedWriteThenRetryAfterIsWrittenWithoutAnAttempt() async throws {
        disk.failNext = 1
        let queue = makeQueue(ScriptedSender(fallback: .success(.status(429, retryAfter: "60"))))
        _ = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        XCTAssertEqual(try stored().map(\.attempts), [0])
        let kind = await queue.pauseKindForTests()
        XCTAssertEqual(kind, .retryAfter)
        XCTAssertEqual(incidents, [.serverIncident(status: 429, retryAfter: 60)])
        await queue.stop()
    }

    func testFailedWriteThenConfigurationFailureIsWrittenAndPauses() async throws {
        disk.failNext = 1
        let queue = makeQueue(ScriptedSender(fallback: .success(.status(401))))
        _ = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        XCTAssertEqual(try stored().map(\.attempts), [0])
        let kind = await queue.pauseKindForTests()
        XCTAssertEqual(kind, .configuration)
        XCTAssertFalse(sink.reports.contains(.configurationRefused(status: 401)))
        XCTAssertTrue(sink.reports.contains(.configurationPause(status: 401)))
        await queue.stop()
    }

    func testFailedWriteThenLocalFailureIsWrittenAsAnAttempt() async throws {
        disk.failNext = 1
        let queue = makeQueue(ScriptedSender(fallback: .failure(LimitsLocalFailure())))
        _ = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        XCTAssertEqual(try stored().map(\.attempts), [1])
        let kind = await queue.pauseKindForTests()
        XCTAssertEqual(kind, .server)
        XCTAssertEqual(sink.reports.filter { if case .localFailure = $0 { return true }; return false },
                       [.localFailure(type: "LimitsLocalFailure")])
        await queue.stop()
    }

    /// The second write fails too: both disk failures reach the repository's limiter and the
    /// online 503 is reported once, as a send outside the queue.
    func testFailedSecondWriteKeepsTheEventOutOfTheQueue() async throws {
        disk.failNext = 2
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = makeQueue(sender)
        _ = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        XCTAssertEqual(disk.writes, 2, "the reserve write and one more")
        XCTAssertEqual(try stored(), [])
        XCTAssertEqual(storageFailures, Array(repeating: .storageFailure(.write, type: "CocoaError"), count: 2))
        XCTAssertEqual(incidents, [.serverIncident(status: 503, retryAfter: nil)])
        let kind = await queue.pauseKindForTests()
        XCTAssertNil(kind)
        await queue.flush()
        let sends = await sender.count
        XCTAssertEqual(sends, 1, "no replay of an event that never reached the disk")
        await queue.stop()
    }

    /// Inside the storage backoff the disk is not tried before the online send, but every event
    /// whose send fails gets its one more write (row 20): one write each after the first event.
    /// Each lost event's 503 is reported as a send outside the queue.
    func testEventsInsideTheStorageBackoffGetOneWriteEachAfterTheirSend() async throws {
        disk.fails = true
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = makeQueue(sender)
        for name in ["a", "b", "c"] {
            _ = await queue.submit(body: eventBody(name), generation: queue.generationToken())
        }
        let sends = await sender.count
        XCTAssertEqual(sends, 3, "each event is sent online once")
        XCTAssertEqual(disk.writes, 4, "a: reserve and one more; b, c: one more only")
        XCTAssertEqual(try stored(), [])
        XCTAssertEqual(storageFailures, Array(repeating: .storageFailure(.write, type: "CocoaError"), count: 4))
        XCTAssertEqual(incidents, Array(repeating: .serverIncident(status: 503, retryAfter: nil), count: 3),
                       "one 503 report per lost event")
        let kind = await queue.pauseKindForTests()
        XCTAssertNil(kind, "nothing was queued, so nothing is paused")
        await queue.stop()
    }

    /// A delivered event inside the storage backoff does not touch the disk at all.
    func testDeliveredEventInsideTheStorageBackoffDoesNotTouchTheDisk() async throws {
        disk.failNext = 2
        let sender = ScriptedSender([.success(.status(503))], fallback: .success(.ok()))
        let queue = makeQueue(sender)
        _ = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        XCTAssertEqual(disk.writes, 2)
        _ = await queue.submit(body: eventBody("b"), generation: queue.generationToken())
        XCTAssertEqual(disk.writes, 2, "no write for a delivered event while the storage backs off")
        await queue.stop()
    }

    /// An event reserved inside the backoff whose send fails is written once the disk works,
    /// even before the backoff has ended.
    func testEventReservedInsideTheBackoffIsWrittenAfterItsFailedSend() async throws {
        disk.fails = true
        let disk = disk!
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let writesAtSend = LimitsCounter()
        let queue = makeQueue { entry in
            if entry.body == eventBody("b") {
                writesAtSend.value = disk.writes
                disk.fails = false
            }
            return try await sender.send(entry)
        }
        _ = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        XCTAssertEqual(disk.writes, 2)
        _ = await queue.submit(body: eventBody("b"), generation: queue.generationToken())
        XCTAssertEqual(writesAtSend.value, 2, "no write at reserve inside the backoff")
        XCTAssertEqual(try stored().map(\.body), [eventBody("b")], "written after the failed send")
        XCTAssertEqual(try stored().first?.attempts, 1)
        XCTAssertEqual(incidents, [.serverIncident(status: 503, retryAfter: nil),
                                   .serverIncident(status: 503, retryAfter: nil)],
                       "a: outside the queue; b: the online attempt of a queued entry")
        await queue.stop()
    }

    func testFailedWritesReachRepositoryAgainAfterBackoff() async throws {
        disk.fails = true
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = makeQueue(sender)
        _ = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        clocks.advance(60)
        _ = await queue.submit(body: eventBody("b"), generation: queue.generationToken())
        let sends = await sender.count
        XCTAssertEqual(sends, 2)
        XCTAssertEqual(disk.writes, 4, "after the backoff the second event tries the disk again")
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(storageFailures, Array(repeating: .storageFailure(.write, type: "CocoaError"), count: 4),
                       "each failure reaches the repository, which limits delivered reports")
        XCTAssertEqual(incidents.count, 2, "one 503 report per lost event")
        await queue.stop()
    }

    /// S5: a clear during the online send wins; the event is not written back.
    func testClearDuringTheOnlineSendSkipsTheSecondWrite() async throws {
        disk.failNext = 1
        let box = QueueBox()
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = makeQueue { entry in
            try await box.queue?.clear()
            return try await sender.send(entry)
        }
        box.queue = queue
        let answer = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        XCTAssertNil(answer)
        let sends = await sender.count
        XCTAssertEqual(sends, 1)
        XCTAssertFalse(disk.everWrote(eventBody("a")))
        XCTAssertEqual(try stored(), [])
        XCTAssertEqual(incidents, [], "the answer to a cleared send is ignored")
        await queue.stop()
    }

    func testClearDuringTheOnlineSendStillReportsALocalFailure() async throws {
        disk.failNext = 1
        let box = QueueBox()
        let queue = makeQueue { _ in
            try await box.queue?.clear()
            throw LimitsLocalFailure()
        }
        box.queue = queue
        _ = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        XCTAssertEqual(try stored(), [])
        XCTAssertEqual(sink.reports.filter { if case .localFailure = $0 { return true }; return false },
                       [.localFailure(type: "LimitsLocalFailure")])
        await queue.stop()
    }

    func testClearDuringTheOnlineSendStillReportsTls() async throws {
        disk.failNext = 1
        let box = QueueBox()
        let queue = makeQueue { _ in
            try await box.queue?.clear()
            throw URLError(.serverCertificateUntrusted)
        }
        box.queue = queue
        _ = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        XCTAssertEqual(try stored(), [])
        XCTAssertEqual(sink.reports.filter { $0 == .tls }.count, 1)
        await queue.stop()
    }

    /// S5: the queue switched off during the online send is not written to.
    func testDisabledDuringTheOnlineSendSkipsTheSecondWrite() async throws {
        disk.failNext = 1
        let config = config!
        let queue = makeQueue { _ in
            config.value = try OfflineQueueSettings(enabled: false)
            return .status(503)
        }
        _ = await queue.submit(body: eventBody("a"), generation: queue.generationToken())
        XCTAssertEqual(disk.writes, 1)
        XCTAssertEqual(try stored(), [])
        XCTAssertEqual(incidents, [.serverIncident(status: 503, retryAfter: nil)])
        await queue.stop()
    }

    /// S5: binding made the body too large; the second write refuses it.
    func testSecondWriteRefusesABindingThatOutgrowsTheLimit() async throws {
        disk.failNext = 1
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = makeQueue(sender)
        let original = body(bytes: 65_536)
        let online = bound(original)
        let reserved = await queue.reserve(body: original, generation: queue.generationToken())
        let held = try XCTUnwrap(reserved)
        XCTAssertFalse(held.persisted)
        _ = await queue.sendReserved(held, body: online)
        await queue.release(held)
        let bodies = await sender.bodies
        XCTAssertEqual(bodies, [online])
        XCTAssertEqual(try stored(), [])
        XCTAssertFalse(disk.everWrote(online))
        XCTAssertEqual(tooLarge, 1)
        XCTAssertEqual(incidents, [.serverIncident(status: 503, retryAfter: nil)])
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        await queue.stop()
    }

    // MARK: - Row 21: a failed removal after delivery

    func testFailedDeleteAfterDeliveryReportsFailuresAndDoesNotResend() async throws {
        let entry = OfflineEventQueue.Entry(id: UUID(), createdAt: clocks.wall, body: eventBody("a"))
        try JSONEncoder().encode([entry]).write(to: file)
        let disk = disk!
        let sender = ScriptedSender(fallback: .success(.ok()))
        let queue = makeQueue { entry in
            let response = try await sender.send(entry)
            disk.fails = true
            return response
        }
        await queue.flush()
        XCTAssertEqual(sink.reports, Array(repeating: .storageFailure(.delete, type: "CocoaError"), count: 2))
        await queue.flush()
        clocks.advance(60)
        await queue.flush()
        let sends = await sender.count
        XCTAssertEqual(sends, 1, "a delivered event is not sent again in this process")
        XCTAssertEqual(sink.reports, Array(repeating: .storageFailure(.delete, type: "CocoaError"), count: 6),
                       "every failed removal reaches the repository; no WRITE report")
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)

        disk.fails = false
        await queue.flush()
        XCTAssertEqual(try stored(), [], "the removal reaches the disk once it works")
        await queue.stop()
    }
}

/// Counts writes and refuses them on demand with a Cocoa disk error.
private final class LimitsDisk: @unchecked Sendable {
    private let lock = NSLock()
    private var refusing = false
    private var refuseNext = 0
    private var count = 0
    private var bodies: [Data] = []

    var fails: Bool {
        get { lock.lock(); defer { lock.unlock() }; return refusing }
        set { lock.lock(); defer { lock.unlock() }; refusing = newValue }
    }
    /// The next `failNext` writes are refused.
    var failNext: Int {
        get { lock.lock(); defer { lock.unlock() }; return refuseNext }
        set { lock.lock(); defer { lock.unlock() }; refuseNext = newValue }
    }
    var writes: Int { lock.lock(); defer { lock.unlock() }; return count }

    /// Whether a write that reached the disk carried an entry with `body`.
    func everWrote(_ body: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return bodies.contains(body)
    }

    func write(_ data: Data, to url: URL) throws {
        let refused: Bool = {
            lock.lock(); defer { lock.unlock() }
            count += 1
            if refuseNext > 0 { refuseNext -= 1; return true }
            if refusing { return true }
            if let entries = try? JSONDecoder().decode([OfflineEventQueue.Entry].self, from: data) {
                bodies += entries.map(\.body)
            }
            return false
        }()
        if refused { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: url, options: .atomic)
    }
}

private final class QueueBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: OfflineEventQueue?
    private var binding = false
    var queue: OfflineEventQueue? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
    var binds: Bool {
        get { lock.lock(); defer { lock.unlock() }; return binding }
        set { lock.lock(); defer { lock.unlock() }; binding = newValue }
    }
}

private struct LimitsLocalFailure: Error {}

private final class LimitsCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    var value: Int {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}
