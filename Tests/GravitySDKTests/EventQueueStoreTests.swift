import XCTest
@testable import GravitySDK

/// Tolerant storage (row 22), creation times (row 23, implausible clocks) and old namespaces.
final class EventQueueStoreTests: XCTestCase {
    private var root: URL!
    private var file: URL { root.appendingPathComponent("events.json") }
    /// 2026-11-21T12:00Z.
    private let synced = Date(timeIntervalSince1970: 1_795_262_400)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func entry(_ name: String, createdAt: Date) -> OfflineEventQueue.Entry {
        OfflineEventQueue.Entry(id: UUID(), createdAt: createdAt, body: eventBody(name))
    }

    private func json(_ entry: OfflineEventQueue.Entry) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(entry))
    }

    private func writeRaw(_ elements: [Any]) throws {
        try JSONSerialization.data(withJSONObject: elements).write(to: file)
    }

    private func stored() throws -> [OfflineEventQueue.Entry] {
        try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
    }

    private func storedRaw() throws -> [[String: Any]] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]] ?? []
    }

    // MARK: - Damaged entries and files (row 22)

    func testEntriesExpireAtMaxAgeButLiveOneMillisecondBeforeIt() async throws {
        let clocks = TestClocks()
        let expired = entry("expired", createdAt: clocks.wall.addingTimeInterval(-60))
        let live = entry("live", createdAt: clocks.wall.addingTimeInterval(-59.999))
        try writeRaw([try json(expired), try json(live)])
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, settings: { try! OfflineQueueSettings(maxAge: 60) },
            now: { clocks.wall }, report: sink.add, monitorFactory: { nil }, send: { _ in .ok() })
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 1)
        XCTAssertEqual(try stored().map(\.id), [live.id])
        XCTAssertEqual(sink.reports, [.dropped(.expired, count: 1)])
        await queue.stop()
    }

    func testNamespaceFilesExpireAtMaxAgeButLiveOneMillisecondBeforeIt() async throws {
        let clocks = TestClocks()
        let expired = root.appendingPathComponent(String(repeating: "a", count: 64) + ".json")
        let live = root.appendingPathComponent(String(repeating: "b", count: 64) + ".json")
        for (url, age) in [(expired, 60.0), (live, 59.999)] {
            try Data("[]".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: clocks.wall.addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        let queue = OfflineEventQueue(fileURL: file, settings: { try! OfflineQueueSettings(maxAge: 60) },
            now: { clocks.wall }, monitorFactory: { nil }, send: { _ in .ok() })
        _ = await queue.pendingCount()
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
        await queue.stop()
    }

    func testDamagedEntryIsSkippedOthersKept() async throws {
        let a = entry("a", createdAt: synced), b = entry("b", createdAt: synced)
        try writeRaw([try json(a), ["id": "x", "body": 5], try json(b)])
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, now: { self.synced }, report: sink.add,
                                      monitorFactory: { nil }, send: { _ in .ok() })
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 2)
        XCTAssertEqual(sink.reports, [.unreadable(lost: 1, futureVersion: 0)])
        XCTAssertEqual(try stored().map(\.id), [a.id, b.id])
        await queue.stop()

        let second = QueueReportSink()
        let again = OfflineEventQueue(fileURL: file, now: { self.synced }, report: second.add,
                                      monitorFactory: { nil }, send: { _ in .ok() })
        let restored = await again.pendingCount()
        XCTAssertEqual(restored, 2)
        XCTAssertEqual(second.reports, [], "the damaged entry left the disk with the first rewrite")
        await again.stop()
    }

    func testNonArrayFileCountsOneLost() async throws {
        try Data("{}".utf8).write(to: file)
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, now: { self.synced }, report: sink.add,
                                      monitorFactory: { nil }, send: { _ in .ok() })
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(sink.reports, [.unreadable(lost: 1, futureVersion: 0)])
        await queue.stop()
    }

    func testLossesOfOneLoadAreOneReportWithTheirSum() async throws {
        var notObject = entry("n", createdAt: synced)
        notObject.body = Data("[1,2]".utf8)
        let kept = entry("k", createdAt: synced)
        try writeRaw([try json(notObject), "text", try json(kept), ["v": 1]])
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, now: { self.synced }, report: sink.add,
                                      monitorFactory: { nil }, send: { _ in .ok() })
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 1)
        _ = await queue.pendingCount()
        XCTAssertEqual(sink.reports, [.unreadable(lost: 3, futureVersion: 0)],
                       "a body that is not a JSON object is a damaged entry, and one load is one report")
        XCTAssertEqual(try stored().map(\.id), [kept.id])
        await queue.stop()
    }

    /// A stored body the sender cannot read (not a JSON object) is a damaged entry, not a local
    /// failure that holds the head of the queue: skipped, counted as lost and removed.
    func testDamagedEntryAtSendIsDroppedAsLostAndPassGoesOn() async throws {
        let a = entry("a", createdAt: synced), b = entry("b", createdAt: synced)
        try JSONEncoder().encode([a, b]).write(to: file)
        let sink = QueueReportSink()
        let sender = ScriptedSender([.failure(OfflineEventQueue.DamagedEntry())], fallback: .success(.ok()))
        let queue = OfflineEventQueue(fileURL: file, now: { self.synced }, report: sink.add,
                                      monitorFactory: { nil }, send: { try await sender.send($0) })
        await queue.flush()
        let sent = await sender.sent.map(\.id)
        XCTAssertEqual(sent, [a.id, b.id])
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(sink.reports, [.unreadable(lost: 1, futureVersion: 0)])
        XCTAssertEqual(try stored(), [])
        await queue.stop()
    }

    func testFutureSchemaEntryIsKeptNotSentNotReported() async throws {
        let a = entry("a", createdAt: synced)
        try writeRaw([try json(a), ["v": 2, "id": "f", "anything": true]])
        let sink = QueueReportSink()
        let sender = ScriptedSender(fallback: .success(.ok()))
        let queue = OfflineEventQueue(fileURL: file, now: { self.synced }, report: sink.add,
                                      monitorFactory: { nil }, send: { try await sender.send($0) })
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 1)
        await queue.flush()
        let sends = await sender.count
        XCTAssertEqual(sends, 1)
        let raw = try storedRaw()
        XCTAssertEqual(raw.count, 1)
        XCTAssertEqual(raw.first?["v"] as? Int, 2)
        XCTAssertEqual(raw.first?["id"] as? String, "f")
        XCTAssertEqual(raw.first?["anything"] as? Bool, true)
        XCTAssertEqual(sink.reports, [])

        // Every later write keeps it; only clear removes it.
        _ = await queue.submit(body: eventBody("c"), generation: queue.generationToken())
        XCTAssertTrue(try storedRaw().contains { $0["id"] as? String == "f" })
        try await queue.clear()
        XCTAssertEqual(try storedRaw().count, 0)
        await queue.stop()
    }

    // MARK: - Creation times (row 23, N7, N8)

    func testFutureCreatedAtIsClampedToNow() async throws {
        let wall = synced
        try JSONEncoder().encode([entry("a", createdAt: wall.addingTimeInterval(3600))]).write(to: file)
        let queue = OfflineEventQueue(fileURL: file, now: { wall }, monitorFactory: { nil }, send: { _ in .ok() })
        _ = await queue.pendingCount()
        XCTAssertEqual(try stored().first?.createdAt, wall)
        await queue.stop()
    }

    func testImplausibleClockDoesNotClamp() async throws {
        let original = entry("a", createdAt: synced)
        try JSONEncoder().encode([original]).write(to: file)
        let bytes = try Data(contentsOf: file)
        let queue = OfflineEventQueue(fileURL: file, now: { Date(timeIntervalSince1970: 300) },
                                      monitorFactory: { nil }, send: { _ in .ok() })
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 1)
        XCTAssertEqual(try stored().first?.createdAt, synced)
        XCTAssertEqual(try Data(contentsOf: file), bytes, "nothing is rewritten while the clock is not set")
        await queue.stop()
    }

    func testEntryQueuedBeforeClockSyncIsRestampedAndDelivered() async throws {
        let clocks = TestClocks()
        clocks.wall = Date(timeIntervalSince1970: 300)
        let sink = QueueReportSink()
        let sender = ScriptedSender([.failure(URLError(.notConnectedToInternet))], fallback: .success(.ok()))
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 }, report: sink.add,
                                      monitorFactory: { nil }, send: { try await sender.send($0) })
        _ = await queue.submit(body: eventBody(), generation: queue.generationToken())
        XCTAssertEqual(try stored().first?.createdAt, Date(timeIntervalSince1970: 300))
        clocks.wall = synced
        _ = await queue.pendingCount()
        XCTAssertEqual(try stored().first?.createdAt, synced, "restamped on disk at the first plausible time")
        await queue.flush()
        let sends = await sender.count
        XCTAssertEqual(sends, 2)
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(sink.reports, [], "the clock sync expires nothing")
        await queue.stop()
    }

    /// A restamp whose write fails stays in memory, so a later prepare does not stamp it again:
    /// the time the disk finally gets is the first plausible one, not a newer one.
    func testRestampDoesNotDriftWhileTheWriteFails() async throws {
        let clocks = TestClocks()
        let first = clocks.wall
        try JSONEncoder().encode([entry("a", createdAt: Date(timeIntervalSince1970: 300))]).write(to: file)
        let fault = WriteFault()
        fault.fails = true
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall }, report: sink.add, clock: { clocks.mono },
                                      monitorFactory: { nil }, write: { try fault.write($0, to: $1) },
                                      send: { _ in .ok() })
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 1, "a refused write does not stop the queue")
        clocks.advance(120)
        _ = await queue.pendingCount()
        fault.fails = false
        clocks.advance(120)
        _ = await queue.pendingCount()
        XCTAssertEqual(try stored().first?.createdAt, first)
        XCTAssertEqual(sink.reports, Array(repeating: .storageFailure(.write, type: "CocoaError"), count: 2))
        await queue.stop()
    }

    // MARK: - Storage failures

    /// The unsaved state decides the reported operation: a removal that fails while a rewrite is
    /// still unsaved is the same failed WRITE, never a second DELETE report.
    func testUnsavedWriteIsNotLoweredToDelete() async throws {
        let clocks = TestClocks()
        try JSONEncoder().encode([entry("a", createdAt: Date(timeIntervalSince1970: 300))]).write(to: file)
        let fault = WriteFault()
        fault.fails = true
        let sink = QueueReportSink()
        let sender = ScriptedSender(fallback: .success(.ok()))
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall }, report: sink.add, clock: { clocks.mono },
                                      monitorFactory: { nil }, write: { try fault.write($0, to: $1) },
                                      send: { try await sender.send($0) })
        await queue.flush()
        let sends = await sender.count
        XCTAssertEqual(sends, 1, "the unsaved restamp does not hold delivery")
        XCTAssertEqual(sink.reports, Array(repeating: .storageFailure(.write, type: "CocoaError"), count: 4))
        await queue.stop()
    }

    /// A failed read is not retried by every wake-up: the next read waits for the storage backoff
    /// (monotonic), while host calls (`pendingCount`, `flush`) still read at once.
    func testReadFailureBacksOffOnMonotonicClock() async throws {
        try JSONEncoder().encode([entry("a", createdAt: synced)]).write(to: file)
        let clocks = TestClocks()
        let reads = ReadCounter()
        reads.fails = true
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall },
            retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) }, report: sink.add,
            clock: { clocks.mono }, monitorFactory: { nil }, read: { try reads.read($0) }, send: { _ in .ok() })
        await queue.start()
        XCTAssertEqual(reads.count, 1)
        for _ in 0..<3 {
            NotificationCenter.default.post(name: .gravitySDKRequestSucceeded, object: nil)
            await waitIdle(queue)
        }
        XCTAssertEqual(reads.count, 1, "wake-ups inside the backoff do not touch the disk")
        clocks.advance(1)
        NotificationCenter.default.post(name: .gravitySDKRequestSucceeded, object: nil)
        await waitIdle(queue)
        XCTAssertEqual(reads.count, 2, "the backoff has ended")
        clocks.advance(1)
        NotificationCenter.default.post(name: .gravitySDKRequestSucceeded, object: nil)
        await waitIdle(queue)
        XCTAssertEqual(reads.count, 2, "the second failure doubles the backoff")
        clocks.advance(1)
        NotificationCenter.default.post(name: .gravitySDKRequestSucceeded, object: nil)
        await waitIdle(queue)
        XCTAssertEqual(reads.count, 3, "the doubled backoff has ended")
        _ = await queue.pendingCount()
        XCTAssertEqual(reads.count, 4, "a host call reads at once")
        XCTAssertEqual(sink.reports, Array(repeating: .storageFailure(.write, type: "CocoaError"), count: 4))
        reads.fails = false
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 1)
        await queue.stop()
    }

    /// An unsaved removal of a delivered entry stops the pass: a restart could resend it, so no
    /// further entry goes out until the disk has the removal (after the storage backoff).
    func testUnsavedDeliveryRemovalStopsThePassUntilWritten() async throws {
        let clocks = TestClocks()
        let a = entry("a", createdAt: clocks.wall), b = entry("b", createdAt: clocks.wall), c = entry("c", createdAt: clocks.wall)
        try JSONEncoder().encode([a, b, c]).write(to: file)
        let fault = WriteFault()
        let sink = QueueReportSink()
        let sender = ScriptedSender(fallback: .success(.ok()))
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall },
            retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) }, report: sink.add,
            clock: { clocks.mono }, monitorFactory: { nil }, write: { try fault.write($0, to: $1) },
            send: { entry in
                let response = try await sender.send(entry)
                if entry.id == a.id { fault.fails = true }
                return response
            })
        await queue.start()
        await waitIdle(queue)
        var sent = await sender.sent.map(\.id)
        XCTAssertEqual(sent, [a.id], "nothing else goes out while the removal is unsaved")
        NotificationCenter.default.post(name: .gravitySDKRequestSucceeded, object: nil)
        await waitIdle(queue)
        sent = await sender.sent.map(\.id)
        XCTAssertEqual(sent, [a.id], "a wake-up inside the backoff does not resume")
        XCTAssertEqual(sink.reports, [.storageFailure(.delete, type: "CocoaError")])

        fault.fails = false
        clocks.advance(60)
        NotificationCenter.default.post(name: .gravitySDKRequestSucceeded, object: nil)
        await waitIdle(queue)
        sent = await sender.sent.map(\.id)
        XCTAssertEqual(sent, [a.id, b.id, c.id], "resumed after the backoff, without duplicates")
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(try stored(), [])
        await queue.stop()
    }

    /// A delivered entry whose removal failed leaves memory at once: a concurrent flight that
    /// saves the queue afterwards must not write it back to disk.
    func testUnsavedDeliveryRemovalIsNotWrittenBackByAnotherFlight() async throws {
        let clocks = TestClocks()
        let a = entry("a", createdAt: clocks.wall)
        try JSONEncoder().encode([a]).write(to: file)
        let fault = WriteFault()
        let gate = HeldSend()
        let held = expectation(description: "online send held")
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 },
            clock: { clocks.mono }, monitorFactory: { nil }, write: { try fault.write($0, to: $1) },
            send: { entry in
                if entry.id == a.id { fault.fails = true; return .ok() }
                held.fulfill()
                await gate.wait()
                // A server failure saves the queue (its attempt count); a network one writes nothing.
                return .status(503)
            })
        let online = Task { await queue.submit(body: eventBody("b"), generation: queue.generationToken()) }
        await fulfillment(of: [held], timeout: 2)
        await queue.flush()
        fault.fails = false
        await gate.release()
        _ = await online.value
        let ids = try stored().map(\.id)
        XCTAssertEqual(ids.count, 1)
        XCTAssertFalse(ids.contains(a.id), "the delivered entry does not come back to disk")
        await queue.stop()
    }

    /// An unsaved rewrite (a restamp) does not hold delivery: both entries go out.
    func testUnsavedRestampDoesNotStopDelivery() async throws {
        let clocks = TestClocks()
        let old = Date(timeIntervalSince1970: 300)
        let a = entry("a", createdAt: old), b = entry("b", createdAt: old)
        try JSONEncoder().encode([a, b]).write(to: file)
        let sink = QueueReportSink()
        let sender = ScriptedSender(fallback: .success(.ok()))
        // Only the restamp of both entries is refused; removals are written.
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall }, report: sink.add, clock: { clocks.mono },
            monitorFactory: { nil }, write: { data, url in
                let entries = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: data)
                if entries.count == 2 { throw CocoaError(.fileWriteOutOfSpace) }
                try data.write(to: url, options: .atomic)
            }, send: { try await sender.send($0) })
        await queue.flush()
        let sent = await sender.sent.map(\.id)
        XCTAssertEqual(sent, [a.id, b.id])
        XCTAssertEqual(try stored(), [])
        XCTAssertEqual(sink.reports, Array(repeating: .storageFailure(.write, type: "CocoaError"), count: 2))
        await queue.stop()
    }

    // MARK: - Old namespaces (I6)

    func testOldNamespaceFilesExpireByTtl() async throws {
        let clocks = TestClocks()
        let old = root.appendingPathComponent(String(repeating: "a", count: 64) + ".json")
        let recent = root.appendingPathComponent(String(repeating: "b", count: 64) + ".json")
        let notes = root.appendingPathComponent("notes.json")
        let live = root.appendingPathComponent(String(repeating: "c", count: 64) + ".json")
        for (url, age) in [(old, 8.0), (recent, 1.0), (notes, 30.0), (live, 8.0)] {
            try Data("[]".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: clocks.wall.addingTimeInterval(-age * 86_400)],
                                                  ofItemAtPath: url.path)
        }
        let liveQueue = EventQueueRegistry.makeQueue(fileURL: live, apiKey: "live", report: { _ in })
        XCTAssertTrue(EventQueueRegistry.liveFileURLs().contains(live.standardizedFileURL))
        let ownFile = root.appendingPathComponent(String(repeating: "d", count: 64) + ".json")
        let queue = OfflineEventQueue(fileURL: ownFile, now: { clocks.wall }, monitorFactory: { nil }, send: { _ in .ok() })
        _ = await queue.pendingCount()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "an old namespace expires by TTL")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: notes.path), "only namespace files are touched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path), "a queue open in this process keeps its file")
        await queue.stop()
        await liveQueue.stop()
    }

    /// The sweep is no part of sending: a queue that is off still deletes the old files of other
    /// namespaces when it starts, and keeps the recent ones.
    func testOldNamespaceFilesExpireWhileTheQueueIsDisabled() async throws {
        let clocks = TestClocks()
        let old = root.appendingPathComponent(String(repeating: "a", count: 64) + ".json")
        let recent = root.appendingPathComponent(String(repeating: "b", count: 64) + ".json")
        for (url, age) in [(old, 8.0), (recent, 1.0)] {
            try Data("[]".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: clocks.wall.addingTimeInterval(-age * 86_400)],
                                                  ofItemAtPath: url.path)
        }
        let ownFile = root.appendingPathComponent(String(repeating: "d", count: 64) + ".json")
        let queue = OfflineEventQueue(fileURL: ownFile, settings: { try! OfflineQueueSettings(enabled: false) },
            now: { clocks.wall }, monitorFactory: { nil }, send: { _ in XCTFail("nothing is sent"); return .ok() })
        await queue.start()
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "an old namespace expires with the queue off")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recent.path))
        await queue.stop()
    }

    func testOldNamespaceFilesWithImplausibleTimesAreDatedAndExpireOneTtlLater() async throws {
        let beforeSync = root.appendingPathComponent(String(repeating: "a", count: 64) + ".json")
        let old = root.appendingPathComponent(String(repeating: "b", count: 64) + ".json")
        let early = Date(timeIntervalSince1970: -1_000_000)
        for (url, modified) in [(beforeSync, early), (old, synced.addingTimeInterval(-8 * 86_400))] {
            try Data("[]".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }
        func modified(_ url: URL) throws -> Date? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        }
        func launch(_ name: Character, at time: Date) async {
            let queue = OfflineEventQueue(fileURL: root.appendingPathComponent(String(repeating: name, count: 64) + ".json"),
                                          now: { time }, monitorFactory: { nil }, send: { _ in .ok() })
            _ = await queue.pendingCount()
            await queue.stop()
        }
        await launch("c", at: Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(try modified(beforeSync), early, "no sweep before the clock is set")
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path), "no sweep before the clock is set")
        await launch("d", at: synced)
        XCTAssertEqual(try modified(beforeSync), synced, "a file from before the clock was set is dated and kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "an old namespace expires by TTL")
        await launch("e", at: synced.addingTimeInterval(604_801))
        XCTAssertFalse(FileManager.default.fileExists(atPath: beforeSync.path), "and expires one TTL after it was dated")
    }

    private func waitIdle(_ queue: OfflineEventQueue) async {
        for _ in 0..<500 {
            if await queue.isIdleForTests() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("queue did not become idle")
    }
}

private final class WriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var refused = false
    var fails: Bool {
        get { lock.lock(); defer { lock.unlock() }; return refused }
        set { lock.lock(); defer { lock.unlock() }; refused = newValue }
    }
    func write(_ data: Data, to url: URL) throws {
        if fails { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: url, options: .atomic)
    }
}

private actor HeldSend {
    private var waiting: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        if released { return }
        await withCheckedContinuation { waiting = $0 }
    }
    func release() {
        released = true
        waiting?.resume()
        waiting = nil
    }
}

private final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0
    private var refused = false
    var count: Int { lock.lock(); defer { lock.unlock() }; return reads }
    var fails: Bool {
        get { lock.lock(); defer { lock.unlock() }; return refused }
        set { lock.lock(); defer { lock.unlock() }; refused = newValue }
    }
    func read(_ url: URL) throws -> Data {
        lock.lock()
        reads += 1
        let refuse = refused
        lock.unlock()
        if refuse { throw CocoaError(.fileReadNoPermission) }
        return try Data(contentsOf: url)
    }
}
