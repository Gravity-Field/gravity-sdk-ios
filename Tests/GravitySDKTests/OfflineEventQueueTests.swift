import XCTest
@testable import GravitySDK

final class OfflineEventQueueTests: XCTestCase {
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    private let body = Data(#"{"user":{"custom":"A"},"data":[{"eventTime":"original"}]}"#.utf8)

    func testWriteBeforeSendAndRestartPreserveExactBody() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.json")
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = OfflineEventQueue(fileURL: file, send: { entry in
            let stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
            XCTAssertTrue(stored.contains { $0.id == entry.id && $0.body == entry.body })
            return try await sender.send(entry)
        })
        let token = queue.generationToken()
        let response = await queue.submit(body: body, generation: token)
        XCTAssertNil(response)
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 1)
        await queue.stop()
        await sender.setFallback(.success(.ok()))
        let restored = OfflineEventQueue(fileURL: file, send: { try await sender.send($0) })
        await restored.flush()
        let count = await sender.count
        let bodies = await sender.bodies
        XCTAssertEqual(count, 2)
        XCTAssertEqual(bodies, [body, body])
        let remaining = await restored.pendingCount()
        XCTAssertEqual(remaining, 0)
        await restored.stop()
    }

    func testClearInvalidatesPendingGenerationAndRetry() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), send: { try await sender.send($0) })
        let token = queue.generationToken()
        _ = await queue.submit(body: body, generation: token)
        try await queue.clear()
        _ = await queue.submit(body: body, generation: token)
        await sender.setFallback(.success(.ok()))
        await queue.flush()
        let count = await sender.count
        let pending = await queue.pendingCount()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(pending, 0)
        await queue.stop()
    }

    func testPersistenceFailureStillSendsOnline() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("not a directory".utf8).write(to: root)
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), send: { try await sender.send($0) })
        _ = await queue.submit(body: body, generation: queue.generationToken())
        let count = await sender.count
        XCTAssertEqual(count, 1)
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        await queue.stop()
    }

    /// 401 and 404 are configuration failures: they keep the entry (until they get their own
    /// pause they follow the server rule); only a rejection (other 4xx) drops it.
    func testRetryableStatusesRetainAndRejectedStatusDoesNotBlock() async throws {
        for status in [408, 429, 500, 503, 400, 401, 404] {
            let root = root()
            defer { try? FileManager.default.removeItem(at: root) }
            let sender = ScriptedSender(fallback: .success(.status(503)))
            await sender.setFallback(.success(.status(status)))
            let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), send: { try await sender.send($0) })
            _ = await queue.submit(body: body, generation: queue.generationToken())
            let pending = await queue.pendingCount()
            XCTAssertEqual(pending, status == 400 ? 0 : 1, "status \(status)")
            await sender.setFallback(.success(.ok()))
            await queue.flush()
            let remaining = await queue.pendingCount()
            XCTAssertEqual(remaining, 0)
            await queue.stop()
        }
    }
}

private final class QueueClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return time }
    func advance(_ value: TimeInterval) { lock.lock(); defer { lock.unlock() }; time.addTimeInterval(value) }
}

private actor HeldRetrySender {
    let started: XCTestExpectation
    private var waiting: CheckedContinuation<Void, Never>?
    private var calls = 0
    private(set) var actualSends = 0
    init(_ started: XCTestExpectation) { self.started = started }
    func send(_ entry: OfflineEventQueue.Entry) async throws -> EventDeliveryResponse {
        calls += 1
        if calls == 1 { actualSends += 1; return .status(503) }
        await withCheckedContinuation { continuation in waiting = continuation; started.fulfill() }
        try Task.checkCancellation()
        actualSends += 1
        return .ok()
    }
    func release() { waiting?.resume(); waiting = nil }
}

extension OfflineEventQueueTests {
    func testTtlAndOverflowDropBeforeTransport() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.json")
        let clock = QueueClock()
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = OfflineEventQueue(fileURL: file, settings: { OfflineQueueSettings(maxEntries: 2, maxAge: 10) },
            now: { clock.now }, send: { try await sender.send($0) })
        let bodies = ["one", "two", "three"].map { Data("{\"id\":\"\($0)\"}".utf8) }
        for body in bodies { _ = await queue.submit(body: body, generation: queue.generationToken()) }
        let stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
        XCTAssertEqual(stored.map(\.body), Array(bodies.suffix(2)))
        clock.advance(11)
        await sender.setFallback(.success(.ok()))
        await queue.flush()
        let count = await sender.count
        let pending = await queue.pendingCount()
        XCTAssertEqual(count, 3)
        XCTAssertEqual(pending, 0)
        await queue.stop()
    }

    func testClearCancelsRetryBeforeItsTransportStartsAndStaysClearedOnRestart() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.json")
        let started = expectation(description: "retry preparation entered")
        let sender = HeldRetrySender(started)
        let queue = OfflineEventQueue(fileURL: file, send: { try await sender.send($0) })
        _ = await queue.submit(body: body, generation: queue.generationToken())
        let retry = Task { await queue.flush() }
        await fulfillment(of: [started], timeout: 2)
        try await queue.clear()
        await sender.release()
        await retry.value
        let sends = await sender.actualSends
        XCTAssertEqual(sends, 1)
        let restored = OfflineEventQueue(fileURL: file, send: { _ in XCTFail("cleared entry sent after restart"); return .status(200) })
        await restored.flush()
        let count = await restored.pendingCount()
        XCTAssertEqual(count, 0)
        await queue.stop()
        await restored.stop()
    }

    func testDisabledQueueKeepsOldEntriesAndUsesDirectDeliveryForNewOnes() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = OfflineQueueConfiguration()
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), settings: { config.value },
            send: { try await sender.send($0) })
        _ = await queue.submit(body: body, generation: queue.generationToken())
        config.value = OfflineQueueSettings(enabled: false)
        await queue.flush()
        await sender.setFallback(.success(.ok()))
        _ = await queue.submit(body: Data("new".utf8), generation: queue.generationToken())
        let pending = await queue.pendingCount()
        let before = await sender.count
        XCTAssertEqual(pending, 1)
        XCTAssertEqual(before, 2)
        config.value = OfflineQueueSettings()
        await queue.flush()
        let after = await sender.count
        XCTAssertEqual(after, 3)
        await queue.stop()
    }

    func testTimerSleepsForThePauseOnTheMonotonicClockAndIsBounded() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let clocks = TestClocks()
        let sleeps = TestRequestRecorder<UInt64>()
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), now: { clocks.wall },
            jitter: { 0.5 }, retrySleep: { nanos in
                sleeps.append(nanos)
                try await Task.sleep(nanoseconds: UInt64.max)
            }, clock: { clocks.mono }, monitorFactory: { nil }, send: { try await sender.send($0) })
        await queue.start()
        _ = await queue.submit(body: body, generation: queue.generationToken())
        await eventually { sleeps.values.last == 5_000_000_000 }
        clocks.wall = clocks.wall.addingTimeInterval(86_400)
        await queue.start()
        XCTAssertEqual(sleeps.values.count, 1, "a wall clock jump does not move the timer")
        // Six more server failures reach the 30 min step; the timer still wakes after at most 18 min.
        for _ in 0..<6 { await queue.flush() }
        let remaining = await queue.pauseRemainingForTests()
        XCTAssertEqual(remaining, 1800, accuracy: 0.001)
        await eventually { sleeps.values.last == 1_080_000_000_000 }
        await sender.setFallback(.success(.ok()))
        await queue.flush()
        let after = await sender.count
        XCTAssertEqual(after, 8)
        await queue.stop()
    }
}

private final class QueueWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var refused = false
    var fails: Bool {
        get { lock.lock(); defer { lock.unlock() }; return refused }
        set { lock.lock(); defer { lock.unlock() }; refused = newValue }
    }
    func write(_ data: Data, to url: URL) throws {
        if fails { throw OfflineQueueError.storageUnavailable }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

extension OfflineEventQueueTests {
    func testAcknowledgementDeletionFailureDoesNotResendAndRecovers() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let fault = QueueWriteFault()
        let sender = ScriptedSender(fallback: .success(.status(503)))
        await sender.setFallback(.success(.ok()))
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"),
            write: { try fault.write($0, to: $1) }, send: { entry in
                let response = try await sender.send(entry)
                fault.fails = true
                return response
            })
        _ = await queue.submit(body: body, generation: queue.generationToken())
        await queue.flush()
        let count = await sender.count
        XCTAssertEqual(count, 1)
        fault.fails = false
        await queue.flush()
        let after = await sender.count
        XCTAssertEqual(after, 1)
        let stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: root.appendingPathComponent("events.json")))
        XCTAssertTrue(stored.isEmpty)
        await queue.stop()
    }

    func testDisabledQueueDoesNotPruneUntilReenabled() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = OfflineQueueConfiguration()
        config.value = OfflineQueueSettings(maxAge: 10)
        let clock = QueueClock()
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), settings: { config.value },
            now: { clock.now }, send: { try await sender.send($0) })
        _ = await queue.submit(body: body, generation: queue.generationToken())
        config.value = OfflineQueueSettings(enabled: false, maxAge: 10)
        clock.advance(11)
        let disabled = await queue.pendingCount()
        XCTAssertEqual(disabled, 1)
        await queue.flush()
        config.value = OfflineQueueSettings(maxAge: 10)
        await queue.flush()
        let enabled = await queue.pendingCount()
        let sends = await sender.count
        XCTAssertEqual(enabled, 0)
        XCTAssertEqual(sends, 1)
        await queue.stop()
    }

    func testFailedLifetimeWriteOnlyPreventsBindingUntilRestart() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let fault = QueueWriteFault()
        let marker = root.appendingPathComponent("identity-lifetime.json")
        let lifetime = EventIdentityLifetime(fileURL: marker, write: { try fault.write($0, to: $1) })
        let file = root.appendingPathComponent("events.json")
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = OfflineEventQueue(fileURL: file, identityLifetime: lifetime, send: { try await sender.send($0) })
        let anonymous = Data(#"{"user":{},"data":[{"eventTime":"original"}]}"#.utf8)
        _ = await queue.submit(body: anonymous, generation: queue.generationToken())
        fault.fails = true
        try lifetime.end()
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        let pending = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
        let current = try await queue.resolveBody(id: pending[0].id,
            body: Data(#"{"user":{"uid":"later"},"data":[]}"#.utf8), generation: queue.generationToken())
        XCTAssertEqual(current?.body, anonymous)
        XCTAssertNotEqual(current?.finalAnonymous, true)
        await queue.stop()
        let fresh = EventIdentityLifetime(fileURL: marker)
        let restored = OfflineEventQueue(fileURL: file, identityLifetime: fresh, send: { try await sender.send($0) })
        let entry = try XCTUnwrap(try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file)).first)
        let proposed = Data(#"{"user":{"uid":"later"},"data":[{"eventTime":"original"}]}"#.utf8)
        let resolved = try await restored.resolveBody(id: entry.id, body: proposed, generation: restored.generationToken())
        XCTAssertEqual(resolved?.body, proposed)
        XCTAssertNotEqual(resolved?.finalAnonymous, true)
        await sender.setFallback(.success(.ok()))
        await restored.flush()
        let bodies = await sender.bodies
        XCTAssertEqual(bodies, [anonymous, proposed])
        await restored.stop()
    }

    func testKnownUserCannotBeReboundAndSameLifetimeAnonymousCanBindOnce() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), send: { _ in throw URLError(.notConnectedToInternet) })
        let anonymous = Data(#"{"user":{},"data":[]}"#.utf8)
        let reservation = await queue.reserve(body: anonymous, generation: queue.generationToken())
        let held = try XCTUnwrap(reservation)
        let known = Data(#"{"user":{"uid":"original"},"data":[]}"#.utf8)
        let first = try await queue.resolveBody(id: held.entry.id, body: known, generation: queue.generationToken())
        XCTAssertEqual(first?.body, known)
        let changed = try await queue.resolveBody(id: held.entry.id, body: Data(#"{"user":{"uid":"new"},"data":[]}"#.utf8), generation: queue.generationToken())
        XCTAssertEqual(changed?.body, known)
        try queue.identityLifetime.end()
        let afterReset = try await queue.resolveBody(id: held.entry.id, body: anonymous, generation: queue.generationToken())
        XCTAssertEqual(afterReset?.body, known)
        await queue.stop()
    }
}

extension OfflineEventQueueTests {
    func testFailedClearBlocksSendsUntilItsDurableRemovalRecovers() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let fault = QueueWriteFault()
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"),
            write: { try fault.write($0, to: $1) }, send: { try await sender.send($0) })
        let beforeClear = queue.generationToken()
        _ = await queue.submit(body: body, generation: beforeClear)
        fault.fails = true
        do { try await queue.clear(); XCTFail("clear must surface a refused storage write") }
        catch { XCTAssertTrue(error is OfflineQueueError) }
        await sender.setFallback(.success(.ok()))
        await queue.flush()
        _ = await queue.submit(body: body, generation: beforeClear)
        let count = await sender.count
        XCTAssertEqual(count, 1)
        fault.fails = false
        await queue.flush()
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        await queue.stop()
    }

    func testDirectReservationSurvivesReenablingQueueDuringSessionWait() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = OfflineQueueConfiguration()
        config.value = OfflineQueueSettings(enabled: false)
        let sender = ScriptedSender(fallback: .success(.status(503)))
        await sender.setFallback(.success(.ok()))
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), settings: { config.value }, send: { try await sender.send($0) })
        let value = await queue.reserve(body: body, generation: queue.generationToken())
        let direct = try XCTUnwrap(value)
        config.value = OfflineQueueSettings()
        _ = await queue.submit(body: body, generation: queue.generationToken())
        let response = await queue.sendReserved(direct, body: body)
        XCTAssertNotNil(response)
        let count = await sender.count
        XCTAssertEqual(count, 2)
        await queue.stop()
    }
}

extension OfflineEventQueueTests {
    func testOnlineAttemptCountsAndAttemptsSurviveRestart() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.json")
        let clocks = TestClocks()
        let sender = ScriptedSender(fallback: .success(.status(500)))
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall }, clock: { clocks.mono },
            monitorFactory: { nil }, send: { try await sender.send($0) })
        _ = await queue.submit(body: body, generation: queue.generationToken())
        await queue.flush()
        await queue.stop()
        let fresh = OfflineEventQueue(fileURL: file, now: { clocks.wall }, clock: { clocks.mono },
            monitorFactory: { nil }, send: { try await sender.send($0) })
        await fresh.flush()
        let stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
        XCTAssertEqual(stored.map(\.attempts), [3], "the online attempt is the first one, and counts survive a restart")
        XCTAssertEqual(stored.first?.firstServerFailureAt, clocks.wall)
        await fresh.stop()
    }
}


extension OfflineEventQueueTests {
    func testZeroTtlStillSendsInitialOnlineEvent() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"),
            settings: { OfflineQueueSettings(maxAge: 0) }, send: { _ in .status(200) })
        let result = await queue.submit(body: body, generation: queue.generationToken())
        XCTAssertNotNil(result)
        let count = await queue.pendingCount()
        XCTAssertEqual(count, 0)
        await queue.stop()
    }

    func testLifetimeCallsDoNotWaitForBindingDiskWrite() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let lifetime = EventIdentityLifetime(fileURL: root.appendingPathComponent("identity.json"))
        let entered = expectation(description: "binding write entered")
        let released = DispatchSemaphore(value: 0)
        let fault = QueueWriteFault()
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), identityLifetime: lifetime,
            write: { data, file in
                if fault.fails { entered.fulfill(); released.wait() }
                try data.write(to: file, options: .atomic)
            }, send: { _ in .status(200) })
        sdk.offlineEventQueue = queue
        let anonymous = Data(#"{"user":{},"data":[]}"#.utf8)
        let held = await queue.reserve(body: anonymous, generation: queue.generationToken())
        let entry = try XCTUnwrap(held?.entry)
        fault.fails = true
        let binding = Task { try await queue.resolveBody(id: entry.id,
            body: Data(#"{"user":{"uid":"old"},"data":[]}"#.utf8), generation: queue.generationToken()) }
        await fulfillment(of: [entered], timeout: 2)
        let callsReturned = expectation(description: "caller operations returned while IO blocked")
        DispatchQueue.main.async {
            _ = lifetime.snapshot()
            sdk.setUser(userId: "new-owner", sessionId: "new-session")
            callsReturned.fulfill()
        }
        await fulfillment(of: [callsReturned], timeout: 2)
        released.signal()
        _ = try await binding.value
        await queue.stop()
    }
}

extension OfflineEventQueueTests {
    func testStorageAndDroppedEntryDiagnostics() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("events.json")
        try Data("corrupt bytes must not enter diagnostics".utf8).write(to: file)
        let reports = QueueReportSink()
        let clock = QueueClock()
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = OfflineEventQueue(fileURL: file, settings: { OfflineQueueSettings(maxEntries: 1, maxAge: 10) },
            now: { clock.now }, report: reports.add, send: { try await sender.send($0) })
        _ = await queue.submit(body: body, generation: queue.generationToken())
        _ = await queue.submit(body: body, generation: queue.generationToken())
        clock.advance(11)
        _ = await queue.pendingCount()
        // The online 503 opens one server incident; the retry budget has its own tests
        // (EventRetryRuleTests, QueueReportTests).
        XCTAssertEqual(reports.reports, [.unreadable(lost: 1, futureVersion: 0), .serverIncident(status: 503, retryAfter: nil),
                                         .dropped(.overflow, count: 1), .dropped(.expired, count: 1)])
        await sender.setFallback(.success(.status(400)))
        _ = await queue.submit(body: body, generation: queue.generationToken())
        XCTAssertEqual(reports.reports.last, .dropped(.rejected, count: 1, status: 400, errors: ["HTTP 400"]))
        XCTAssertEqual(reports.reports.count, 5, "failed attempts themselves are not reported")
        await queue.stop()

        let failed = QueueReportSink()
        let refused = OfflineEventQueue(fileURL: root.appendingPathComponent("refused.json"),
            report: failed.add, write: { _, _ in throw OfflineQueueError.storageUnavailable }, send: { _ in .status(200) })
        let response = await refused.submit(body: body, generation: refused.generationToken())
        XCTAssertNotNil(response)
        let pending = await refused.pendingCount()
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(failed.reports, [.storageFailure(.write, type: "OfflineQueueError")])
        await refused.stop()
    }
}

extension OfflineEventQueueTests {
    func testLifetimeSnapshotDoesNotWaitForPreferencesCommit() async throws {
        let name = "GravitySDK.queue-lock.\(UUID())"
        let defaults = try XCTUnwrap(BlockingQueueDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let prefs = Prefs(userDefaults: defaults)
        try prefs.restoreUserId("old")
        let lifetime = EventIdentityLifetime(storage: prefs)
        let entered = expectation(description: "preference commit entered")
        let gate = DispatchSemaphore(value: 0)
        defaults.beforeSync = { entered.fulfill(); gate.wait() }
        let commit = Task.detached { try prefs.restoreUserId("next") }
        await fulfillment(of: [entered], timeout: 2)
        let returned = expectation(description: "snapshot returns without waiting for disk")
        DispatchQueue.main.async { _ = lifetime.snapshot(); lifetime.endInMemory(); returned.fulfill() }
        await fulfillment(of: [returned], timeout: 2)
        gate.signal()
        try await commit.value
        defaults.beforeSync = nil
    }
}

private final class BlockingQueueDefaults: UserDefaults {
    var beforeSync: (() -> Void)?
    override func synchronize() -> Bool { beforeSync?(); return super.synchronize() }
}


extension OfflineEventQueueTests {
    func testReadFailurePreservesIntactQueueAndRetriesAfterAccessReturns() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("events.json")
        let original = try JSONEncoder().encode([OfflineEventQueue.Entry(id: UUID(), createdAt: Date(), body: body)])
        try original.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        XCTAssertThrowsError(try Data(contentsOf: file), "fixture must deny file reads")
        let reports = QueueReportSink()
        let sender = ScriptedSender(fallback: .success(.status(503)))
        await sender.setFallback(.success(.ok()))
        let queue = OfflineEventQueue(fileURL: file, report: reports.add, send: { try await sender.send($0) })
        let response = await queue.submit(body: body, generation: queue.generationToken())
        XCTAssertNotNil(response, "the new event still sends online")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), original, "IO failure must never reset intact data")
        XCTAssertEqual(reports.reports, [.storageFailure(.write, type: "CocoaError")],
                       "a read failure is reported once, and an unreadable file is not a damaged one")
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 1, "reading retries after access returns")
        await queue.flush()
        let sends = await sender.count
        XCTAssertEqual(sends, 2, "the old queued event survives and the online event was best effort")
        await queue.stop()
    }

    func testSuccessfulRequestResumesNetworkPauseWithoutWaitingForTimer() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let resumed = expectation(description: "request success resumes network pause")
        let sender = NetworkRecoverySender(resumed)
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"),
            retrySleep: { _ in try await Task.sleep(nanoseconds: UInt64.max) }, monitorFactory: { nil },
            send: { try await sender.send($0) })
        await queue.start()
        _ = await queue.submit(body: body, generation: queue.generationToken())
        NotificationCenter.default.post(name: .gravitySDKRequestSucceeded, object: nil)
        await fulfillment(of: [resumed], timeout: 1)
        await queue.stop()
    }

    func testQueuedNetworkFailureIsNotReported() async throws {
        // A queued network failure is not reported at all, so nothing of its address or of
        // the volatile URLError text can reach a report.
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let reports = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), report: reports.add, send: { entry in
            throw URLError(.cannotConnectToHost, userInfo: [NSURLErrorFailingURLStringErrorKey: "http://localhost/event?token=SECRET",
                "volatile": "LocalDataTask <\(UUID())> 0x\(UUID())"])
        })
        _ = await queue.submit(body: body, generation: queue.generationToken())
        await queue.flush()
        XCTAssertEqual(reports.reports, [])
        await queue.stop()
    }
}

private actor NetworkRecoverySender {
    let resumed: XCTestExpectation
    private var calls = 0
    init(_ resumed: XCTestExpectation) { self.resumed = resumed }
    func send(_ entry: OfflineEventQueue.Entry) throws -> EventDeliveryResponse {
        calls += 1
        if calls == 1 { throw URLError(.cannotConnectToHost) }
        resumed.fulfill()
        return .status(200)
    }
}

extension OfflineEventQueueTests {
    func testKnownSessionCannotBeReplacedByLaterSessionForTheSameUid() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), send: { _ in .status(200) })
        let original = Data(#"{"user":{"uid":"same","ses":"at-enqueue"},"data":[]}"#.utf8)
        let reservation = await queue.reserve(body: original, generation: queue.generationToken())
        let held = try XCTUnwrap(reservation)
        let later = Data(#"{"user":{"uid":"same","ses":"later-session"},"data":[]}"#.utf8)
        let resolved = try await queue.resolveBody(id: held.entry.id, body: later, generation: queue.generationToken())
        XCTAssertEqual(resolved?.body, original, "A queued event keeps the session known at enqueue time")
        await queue.stop()
    }

    func testDefaultCapacityAndSevenDayExpiryOnRestoredQueue() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.json")
        let clock = QueueClock()
        // Model a process restart with 501 durable entries, avoiding 501 write cycles.
        let entries = (0...500).map { index in
            OfflineEventQueue.Entry(id: UUID(), createdAt: clock.now,
                body: Data("{\"index\":\(index)}".utf8))
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: file)
        let queue = OfflineEventQueue(fileURL: file, now: { clock.now }, send: { _ in XCTFail("Counting must not send"); return .status(200) })
        let count = await queue.pendingCount()
        XCTAssertEqual(count, 500)
        let retained = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
        XCTAssertEqual(retained.map(\.id), Array(entries.suffix(500)).map(\.id), "Overflow keeps newest 500 entries")
        clock.advance(7 * 24 * 60 * 60)
        let atBoundary = await queue.pendingCount()
        XCTAssertEqual(atBoundary, 500, "Flutter retains entries exactly at the max age")
        clock.advance(0.001)
        let expired = await queue.pendingCount()
        XCTAssertEqual(expired, 0)
        await queue.stop()
    }
}
