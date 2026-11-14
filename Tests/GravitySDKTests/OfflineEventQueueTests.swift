import XCTest
@testable import GravitySDK

private actor QueueSender {
    var bodies: [Data] = []
    var status = 503
    func setStatus(_ value: Int) { status = value }
    func send(_ entry: OfflineEventQueue.Entry) throws -> Data {
        bodies.append(entry.body)
        if !(200...299).contains(status) { throw NetworkError.httpError(statusCode: status) }
        return Data(#"{"campaigns":[]}"#.utf8)
    }
    var count: Int { bodies.count }
}

final class OfflineEventQueueTests: XCTestCase {
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    private let body = Data(#"{"user":{"custom":"A"},"data":[{"eventTime":"original"}]}"#.utf8)

    func testWriteBeforeSendAndRestartPreserveExactBody() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.json")
        let sender = QueueSender()
        let queue = OfflineEventQueue(fileURL: file, send: { entry in
            let stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
            XCTAssertTrue(stored.contains { $0.id == entry.id && $0.body == entry.body })
            return try await sender.send(entry)
        })
        let token = queue.generationToken()
        let response = await queue.submit(body: body, endpoint: "http://localhost/event", generation: token)
        XCTAssertNil(response)
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 1)
        await queue.stop()
        await sender.setStatus(200)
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
        let sender = QueueSender()
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), send: { try await sender.send($0) })
        let token = queue.generationToken()
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: token)
        try await queue.clear()
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: token)
        await sender.setStatus(200)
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
        let sender = QueueSender()
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), send: { try await sender.send($0) })
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        let count = await sender.count
        XCTAssertEqual(count, 1)
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        await queue.stop()
    }

    func testRetryableStatusesRetainAndPermanentStatusesDoNotBlock() async throws {
        for status in [408, 429, 500, 503, 400, 401, 404] {
            let root = root()
            defer { try? FileManager.default.removeItem(at: root) }
            let sender = QueueSender()
            await sender.setStatus(status)
            let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), send: { try await sender.send($0) })
            _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
            let pending = await queue.pendingCount()
            XCTAssertEqual(pending, [408, 429, 500, 503].contains(status) ? 1 : 0, "status \(status)")
            await sender.setStatus(200)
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
    func send(_ entry: OfflineEventQueue.Entry) async throws -> Data {
        calls += 1
        if calls == 1 { actualSends += 1; throw NetworkError.httpError(statusCode: 503) }
        await withCheckedContinuation { continuation in waiting = continuation; started.fulfill() }
        try Task.checkCancellation()
        actualSends += 1
        return Data(#"{"campaigns":[]}"#.utf8)
    }
    func release() { waiting?.resume(); waiting = nil }
}

extension OfflineEventQueueTests {
    func testTtlAndOverflowDropBeforeTransport() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.json")
        let clock = QueueClock()
        let sender = QueueSender()
        let queue = OfflineEventQueue(fileURL: file, settings: { OfflineQueueSettings(maxEntries: 2, maxAge: 10) },
            now: { clock.now }, send: { try await sender.send($0) })
        let bodies = ["one", "two", "three"].map { Data("{\"id\":\"\($0)\"}".utf8) }
        for body in bodies { _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken()) }
        let stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
        XCTAssertEqual(stored.map(\.body), Array(bodies.suffix(2)))
        clock.advance(11)
        await sender.setStatus(200)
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
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        let retry = Task { await queue.flush() }
        await fulfillment(of: [started], timeout: 2)
        try await queue.clear()
        await sender.release()
        await retry.value
        let sends = await sender.actualSends
        XCTAssertEqual(sends, 1)
        let restored = OfflineEventQueue(fileURL: file, send: { _ in XCTFail("cleared entry sent after restart"); return Data() })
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
        let sender = QueueSender()
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), settings: { config.value },
            send: { try await sender.send($0) })
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        config.value = OfflineQueueSettings(enabled: false)
        await queue.flush()
        await sender.setStatus(200)
        _ = await queue.submit(body: Data("new".utf8), endpoint: "http://localhost/event", generation: queue.generationToken())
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

    func testCorruptStorageResetsAndKeepsDelivering() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("events.json")
        let corrupt = Data("broken".utf8)
        try corrupt.write(to: file)
        let sender = QueueSender()
        let queue = OfflineEventQueue(fileURL: file, send: { try await sender.send($0) })
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        let count = await sender.count
        XCTAssertEqual(count, 1)
        XCTAssertNotEqual(try Data(contentsOf: file), corrupt)
        await sender.setStatus(200)
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        let recovered = await sender.count
        XCTAssertEqual(recovered, 2)
        await queue.stop()
    }

    func testServerBackoffSurvivesStartupAndTimerIsBounded() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let sender = QueueSender()
        let clock = QueueClock()
        let armed = expectation(description: "backoff timer armed")
        armed.assertForOverFulfill = false
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), now: { clock.now }, jitter: { 0.5 },
            retrySleep: { nanos in
                XCTAssertEqual(nanos, 5_000_000_000)
                armed.fulfill()
                try await Task.sleep(nanoseconds: UInt64.max)
            }, send: { try await sender.send($0) })
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        await queue.start()
        await fulfillment(of: [armed], timeout: 2)
        let before = await sender.count
        XCTAssertEqual(before, 1)
        await sender.setStatus(200)
        await queue.flush()
        let after = await sender.count
        XCTAssertEqual(after, 2)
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
        let sender = QueueSender()
        await sender.setStatus(200)
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"),
            write: { try fault.write($0, to: $1) }, send: { entry in
                let response = try await sender.send(entry)
                fault.fails = true
                return response
            })
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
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
        let sender = QueueSender()
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), settings: { config.value },
            now: { clock.now }, send: { try await sender.send($0) })
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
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
        let sender = QueueSender()
        let queue = OfflineEventQueue(fileURL: file, identityLifetime: lifetime, send: { try await sender.send($0) })
        let anonymous = Data(#"{"user":{},"data":[{"eventTime":"original"}]}"#.utf8)
        _ = await queue.submit(body: anonymous, endpoint: "http://localhost/event", generation: queue.generationToken())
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
        await sender.setStatus(200)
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
        let reservation = await queue.reserve(body: anonymous, endpoint: "http://localhost/event", generation: queue.generationToken())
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
        let sender = QueueSender()
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"),
            write: { try fault.write($0, to: $1) }, send: { try await sender.send($0) })
        let beforeClear = queue.generationToken()
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: beforeClear)
        fault.fails = true
        do { try await queue.clear(); XCTFail("clear must surface a refused storage write") }
        catch { XCTAssertTrue(error is OfflineQueueError) }
        await sender.setStatus(200)
        await queue.flush()
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: beforeClear)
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
        let sender = QueueSender()
        await sender.setStatus(200)
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), settings: { config.value }, send: { try await sender.send($0) })
        let value = await queue.reserve(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        let direct = try XCTUnwrap(value)
        config.value = OfflineQueueSettings()
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        let response = await queue.sendReserved(direct, body: body)
        XCTAssertNotNil(response)
        let count = await sender.count
        XCTAssertEqual(count, 2)
        await queue.stop()
    }
}

extension OfflineEventQueueTests {
    func testServerLimitExcludesOnlineAttemptAndSurvivesRestart() async throws {
        for status in [408, 429, 500, 503] {
            let root = root()
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("events.json")
            let sender = QueueSender()
            await sender.setStatus(status)
            let queue = OfflineEventQueue(fileURL: file, send: { try await sender.send($0) })
            _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
            for _ in 0..<3 { await queue.flush() }
            let beforeRestart = await queue.pendingCount()
            XCTAssertEqual(beforeRestart, 1, "online failure is excluded: \(status)")
            await queue.stop()
            let fresh = OfflineEventQueue(fileURL: file, send: { try await sender.send($0) })
            await fresh.flush()
            let afterFourth = await fresh.pendingCount()
            XCTAssertEqual(afterFourth, 1, "four counted failures retain the entry")
            await fresh.flush()
            let afterFifth = await fresh.pendingCount()
            XCTAssertEqual(afterFifth, 0, "fifth queued server failure drops: \(status)")
            await fresh.flush()
            let sends = await sender.count
            XCTAssertEqual(sends, 6, "one online attempt plus five queued attempts")
            await fresh.stop()
        }
    }

    func testNetworkFailuresDoNotConsumeOrResetServerBudgetAndDropUnblocksNextEvent() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("events.json")
        let sender = MixedFailureSender()
        let queue = OfflineEventQueue(fileURL: file, send: { try await sender.send($0) })
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        // Four counted server failures, then six network failures; neither
        // exhausting nor resetting the server budget is permitted.
        for _ in 0..<10 { await queue.flush() }
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 1)
        let held = await queue.reserve(body: Data(#"{"user":{"custom":"B"},"data":[]}"#.utf8),
            endpoint: "http://localhost/event", generation: queue.generationToken())
        let next = try XCTUnwrap(held)
        await queue.release(next)
        await queue.flush()
        let remaining = await queue.pendingCount()
        XCTAssertEqual(remaining, 0, "fifth server failure drops A and the same drain sends B")
        let aSends = await sender.aSends
        let bSends = await sender.bSends
        XCTAssertEqual(aSends, 12)
        XCTAssertEqual(bSends, 1)
        await queue.stop()
    }
}

private actor MixedFailureSender {
    private(set) var aSends = 0
    private(set) var bSends = 0
    func send(_ entry: OfflineEventQueue.Entry) throws -> Data {
        let body = try JSONSerialization.jsonObject(with: entry.body) as? [String: Any]
        if (body?["user"] as? [String: String])?["custom"] == "B" {
            bSends += 1
            return Data()
        }
        aSends += 1
        if (6...11).contains(aSends) { throw URLError(.notConnectedToInternet) }
        throw NetworkError.httpError(statusCode: 503)
    }
}


extension OfflineEventQueueTests {
    func testZeroTtlStillSendsInitialOnlineEvent() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"),
            settings: { OfflineQueueSettings(maxAge: 0) }, send: { _ in Data() })
        let result = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        XCTAssertNotNil(result)
        let count = await queue.pendingCount()
        XCTAssertEqual(count, 0)
        await queue.stop()
    }

    func testNewShortRetryReplacesOlderLongTimer() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("events.json")
        let clock = QueueClock()
        var old = OfflineEventQueue.Entry(id: UUID(), createdAt: clock.now, endpoint: "http://localhost/event", body: body)
        old.retryAt = clock.now.addingTimeInterval(900)
        try JSONEncoder().encode([old]).write(to: file)
        let long = expectation(description: "long timer")
        let short = expectation(description: "new short timer")
        long.assertForOverFulfill = false
        short.assertForOverFulfill = false
        let queue = OfflineEventQueue(fileURL: file, now: { clock.now }, jitter: { 0.5 }, retrySleep: { nanos in
            if nanos == 900_000_000_000 { long.fulfill() }
            if nanos == 5_000_000_000 { short.fulfill() }
            try await Task.sleep(nanoseconds: UInt64.max)
        }, send: { _ in throw NetworkError.httpError(statusCode: 503) })
        await queue.start()
        await fulfillment(of: [long], timeout: 2)
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        await fulfillment(of: [short], timeout: 2)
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
            }, send: { _ in Data() })
        sdk.offlineEventQueue = queue
        let anonymous = Data(#"{"user":{},"data":[]}"#.utf8)
        let held = await queue.reserve(body: anonymous, endpoint: "http://localhost/event", generation: queue.generationToken())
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

private final class QueueReports: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func add(_ value: String) { lock.lock(); defer { lock.unlock() }; stored.append(value) }
    var messages: [String] { lock.lock(); defer { lock.unlock() }; return stored }
}

extension OfflineEventQueueTests {
    func testStorageAndDroppedEntryDiagnostics() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("events.json")
        try Data("corrupt bytes must not enter diagnostics".utf8).write(to: file)
        let reports = QueueReports()
        let clock = QueueClock()
        let sender = QueueSender()
        let queue = OfflineEventQueue(fileURL: file, settings: { OfflineQueueSettings(maxEntries: 1, maxAge: 10) },
            now: { clock.now }, report: { reports.add($0) }, send: { try await sender.send($0) })
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        clock.advance(11)
        _ = await queue.pendingCount()
        XCTAssertEqual(reports.messages.filter { $0.contains("corrupt_store") }.count, 1)
        XCTAssertEqual(reports.messages.filter { $0.contains("dropped: overflow") }.count, 1)
        XCTAssertEqual(reports.messages.filter { $0.contains("dropped: expired") }.count, 1)
        XCTAssertFalse(reports.messages.contains { $0.contains("corrupt bytes") })
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        for _ in 0..<5 { await queue.flush() }
        XCTAssertEqual(reports.messages.filter { $0.contains("server attempt limit") }.count, 1)
        await sender.setStatus(400)
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        XCTAssertTrue(reports.messages.contains { $0.contains("event failed (rejected)") })
        await queue.stop()

        let failed = QueueReports()
        let refused = OfflineEventQueue(fileURL: root.appendingPathComponent("refused.json"),
            report: { failed.add($0) }, write: { _, _ in throw OfflineQueueError.storageUnavailable }, send: { _ in Data() })
        let response = await refused.submit(body: body, endpoint: "http://localhost/event", generation: refused.generationToken())
        XCTAssertNotNil(response)
        let pending = await refused.pendingCount()
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(failed.messages.filter { $0.contains("storage failure: reserve") }.count, 1)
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
    func testFiftyEntryServerPauseIsQueueWideAcrossRepeatedStartsAndSuccessNotifications() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = QueueClock()
        let sender = QueueSender()
        let file = root.appendingPathComponent("events.json")
        let queue = OfflineEventQueue(fileURL: file, now: { clock.now }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: UInt64.max) }, send: { try await sender.send($0) })
        for _ in 0..<50 {
            let held = await queue.reserve(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
            await queue.release(try XCTUnwrap(held))
        }
        await queue.start()
        await queue.start()
        await queue.start()
        let duringPause = await sender.count
        XCTAssertEqual(duringPause, 1, "S05: the second ready entry must share the first entry's server pause")
        NotificationCenter.default.post(name: .gravitySDKRequestSucceeded, object: nil)
        await queue.start()
        let afterForeignSuccess = await sender.count
        XCTAssertEqual(afterForeignSuccess, 1, "an unrelated success cannot pierce a server pause")
        var stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
        XCTAssertEqual(stored[0].retryAt, clock.now.addingTimeInterval(5))
        clock.advance(5)
        await queue.start()
        let afterWake = await sender.count
        XCTAssertEqual(afterWake, 2)
        stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
        XCTAssertEqual(stored[0].retryAt, clock.now.addingTimeInterval(15))
        await sender.setStatus(200)
        clock.advance(15)
        await queue.start()
        let allDelivered = await sender.count
        XCTAssertEqual(allDelivered, 52, "two failed head requests then all 50 entries, FIFO")
        await sender.setStatus(503)
        let fresh = await queue.reserve(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        await queue.release(try XCTUnwrap(fresh))
        await queue.start()
        stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
        XCTAssertEqual(stored[0].retryAt, clock.now.addingTimeInterval(5), "success resets the global backoff")
        await queue.stop()
    }
}


extension OfflineEventQueueTests {
    func testServerQueuePauseSurvivesQueueReconstruction() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = QueueClock()
        let sender = QueueSender()
        let file = root.appendingPathComponent("events.json")
        let first = OfflineEventQueue(fileURL: file, now: { clock.now }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: UInt64.max) }, send: { try await sender.send($0) })
        for _ in 0..<50 {
            let held = await first.reserve(body: body, endpoint: "http://localhost/event", generation: first.generationToken())
            await first.release(try XCTUnwrap(held))
        }
        await first.start()
        await first.stop()
        let restored = OfflineEventQueue(fileURL: file, now: { clock.now }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: UInt64.max) }, send: { try await sender.send($0) })
        await restored.start()
        let paused = await sender.count
        XCTAssertEqual(paused, 1, "restart must not advance to the ready second entry during the saved pause")
        await sender.setStatus(200)
        clock.advance(5)
        await restored.start()
        let delivered = await sender.count
        XCTAssertEqual(delivered, 51)
        await restored.stop()
    }
}

extension OfflineEventQueueTests {
    func testReadFailurePreservesIntactQueueAndRetriesAfterAccessReturns() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("events.json")
        let original = try JSONEncoder().encode([OfflineEventQueue.Entry(id: UUID(), createdAt: Date(),
            endpoint: "http://localhost/event", body: body)])
        try original.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        XCTAssertThrowsError(try Data(contentsOf: file), "fixture must deny file reads")
        let reports = QueueReports()
        let sender = QueueSender()
        await sender.setStatus(200)
        let queue = OfflineEventQueue(fileURL: file, report: { reports.add($0) }, send: { try await sender.send($0) })
        let response = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        XCTAssertNotNil(response, "the new event still sends online")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try Data(contentsOf: file), original, "IO failure must never reset intact data")
        XCTAssertFalse(reports.messages.contains { $0.contains("corrupt_store") })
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
        _ = await queue.submit(body: body, endpoint: "http://localhost/event", generation: queue.generationToken())
        NotificationCenter.default.post(name: .gravitySDKRequestSucceeded, object: nil)
        await fulfillment(of: [resumed], timeout: 1)
        await queue.stop()
    }

    func testNetworkDiagnosticIsStableAndContainsOnlyCodeAndSanitizedEndpoint() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let reports = QueueReports()
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), report: { reports.add($0) }, send: { entry in
            throw URLError(.cannotConnectToHost, userInfo: [NSURLErrorFailingURLStringErrorKey: entry.endpoint,
                "volatile": "LocalDataTask <\(UUID())> 0x\(UUID())"])
        })
        _ = await queue.submit(body: body, endpoint: "http://localhost/event?token=SECRET", generation: queue.generationToken())
        await queue.flush()
        let failures = reports.messages.filter { $0.contains("event failed") }
        XCTAssertEqual(failures.count, 2)
        let texts = failures.map { String($0.drop(while: { $0 != ":" }).dropFirst()) }
        XCTAssertEqual(texts[0], texts[1], "same failure must yield the same diagnostic text")
        XCTAssertTrue(texts[0].contains("POST http://localhost/event -> URLError(-1004)"))
        XCTAssertFalse(texts[0].contains("LocalDataTask"))
        XCTAssertFalse(texts[0].contains("SECRET"))
        await queue.stop()
    }
}

private actor NetworkRecoverySender {
    let resumed: XCTestExpectation
    private var calls = 0
    init(_ resumed: XCTestExpectation) { self.resumed = resumed }
    func send(_ entry: OfflineEventQueue.Entry) throws -> Data {
        calls += 1
        if calls == 1 { throw URLError(.cannotConnectToHost) }
        resumed.fulfill()
        return Data()
    }
}

extension OfflineEventQueueTests {
    func testKnownSessionCannotBeReplacedByLaterSessionForTheSameUid() async throws {
        let root = root()
        defer { try? FileManager.default.removeItem(at: root) }
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), send: { _ in Data() })
        let original = Data(#"{"user":{"uid":"same","ses":"at-enqueue"},"data":[]}"#.utf8)
        let reservation = await queue.reserve(body: original, endpoint: "http://localhost/event", generation: queue.generationToken())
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
            OfflineEventQueue.Entry(id: UUID(), createdAt: clock.now, endpoint: "http://localhost/event",
                body: Data("{\"index\":\(index)}".utf8))
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: file)
        let queue = OfflineEventQueue(fileURL: file, now: { clock.now }, send: { _ in XCTFail("Counting must not send"); return Data() })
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
