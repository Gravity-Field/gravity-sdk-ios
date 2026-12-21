import XCTest
@testable import GravitySDK

/// Row 13 and decision 9: `clearQueue` empties every namespace, ends a network or configuration
/// pause and keeps a server or `Retry-After` pause; the modal WRIMP store is not the queue (N3,
/// I12), and its per-URL progress survives a restart (N6).
final class EventQueueClearTests: XCTestCase {
    private var root: URL!
    private var file: URL { root.appendingPathComponent("events.json") }
    private let clocks = TestClocks()
    private let sink = QueueReportSink()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        EventQueueRegistry.rootOverrideForTests = nil
        try? FileManager.default.removeItem(at: root)
    }

    private func queue(_ sender: ScriptedSender, write: (@Sendable (Data, URL) throws -> Void)? = nil) -> OfflineEventQueue {
        let clocks = clocks
        return OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) }, report: sink.add,
            clock: { clocks.mono }, monitorFactory: { nil },
            write: write ?? { data, url in try data.write(to: url, options: .atomic) },
            send: { try await sender.send($0) })
    }

    private func entries(_ names: [String], at time: Date = Date()) -> [[String: Any]] {
        names.map { name in
            let entry = OfflineEventQueue.Entry(id: UUID(), createdAt: time, body: eventBody(name))
            return try! JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as! [String: Any]
        }
    }

    private func store(_ elements: [[String: Any]], at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: elements).write(to: url)
    }

    private func storedCount(_ url: URL) throws -> Int {
        (try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [Any])?.count ?? -1
    }

    // MARK: - Every namespace

    func testClearQueueClearsEveryNamespace() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let root = fixture.root
        EventQueueRegistry.rootOverrideForTests = root
        let a = EventQueueRegistry.queue(apiKey: "clear-a", section: "s")
        let b = EventQueueRegistry.queue(apiKey: "clear-b", section: "s")
        XCTAssertFalse(a === b)
        let future: [String: Any] = ["v": OfflineEventQueue.schema + 1, "id": UUID().uuidString]
        try store(entries(["a1", "a2"]) + [future], at: a.fileURL)
        try store(entries(["b1", "b2"]), at: b.fileURL)
        let stale = root.appendingPathComponent(String(repeating: "c", count: 64) + ".json")
        try store(entries(["c1"]), at: stale)
        let foreign = root.appendingPathComponent("notes.json")
        let near = root.appendingPathComponent(String(repeating: "e", count: 63) + ".json")
        try Data("{}".utf8).write(to: foreign)
        try Data("[]".utf8).write(to: near)
        let beforeA = await a.pendingCount()
        let beforeB = await b.pendingCount()
        XCTAssertEqual([beforeA, beforeB], [2, 2])

        try await sdk.clearQueue()

        let afterA = await a.pendingCount()
        let afterB = await b.pendingCount()
        XCTAssertEqual([afterA, afterB], [0, 0])
        XCTAssertEqual(try storedCount(a.fileURL), 0, "a newer schema's entries go too")
        XCTAssertEqual(try storedCount(b.fileURL), 0, "an open queue empties its own file")
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "an unopened namespace file is deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreign.path), "only namespace files are touched")
        XCTAssertTrue(FileManager.default.fileExists(atPath: near.path), "the name must match exactly")
        withExtendedLifetime(fixture) {}
    }

    func testClearQueueDeletesOtherFilesEvenWhenOneQueueFails() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let root = fixture.root
        EventQueueRegistry.rootOverrideForTests = root
        // Only the queue's write fails: its directory can be listed but not written.
        let readOnly = root.appendingPathComponent("read-only", isDirectory: true)
        try FileManager.default.createDirectory(at: readOnly, withIntermediateDirectories: true)
        let broken = EventQueueRegistry.makeQueue(fileURL: readOnly.appendingPathComponent("events.json"), apiKey: "broken")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnly.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnly.path) }
        XCTAssertNoThrow(try FileManager.default.contentsOfDirectory(atPath: readOnly.path), "the listing works")
        let stale = root.appendingPathComponent(String(repeating: "d", count: 64) + ".json")
        try store(entries(["d1"]), at: stale)
        do {
            try await sdk.clearQueue()
            XCTFail("a queue that could not be cleared must surface")
        } catch {
            XCTAssertEqual(error as? OfflineQueueError, .storageUnavailable)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "the other files still go")
        withExtendedLifetime((fixture, broken)) {}
    }

    func testClearQueueFailsWhenTheRootCannotBeListed() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        let notADirectory = fixture.root.appendingPathComponent("events-root")
        try Data("file".utf8).write(to: notADirectory)
        EventQueueRegistry.rootOverrideForTests = notADirectory
        do {
            try await sdk.clearQueue()
            XCTFail("an unlisted directory may still hold events")
        } catch {
            XCTAssertEqual(error as? OfflineQueueError, .storageUnavailable)
        }
        EventQueueRegistry.rootOverrideForTests = fixture.root.appendingPathComponent("missing")
        try await sdk.clearQueue() // a missing directory holds nothing
        withExtendedLifetime(fixture) {}
    }

    // MARK: - Pauses

    func testClearKeepsServerAndRetryAfterPauses() async throws {
        try store(entries(["a"], at: clocks.wall), at: file)
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let q = queue(sender)
        await q.start()
        let server = await q.pauseKindForTests()
        XCTAssertEqual(server, .server)
        clocks.advance(2)
        try await q.clear()
        let kept = await q.pauseKindForTests()
        XCTAssertEqual(kept, .server, "a server pause is the server's request")
        let left = await q.pauseRemainingForTests()
        XCTAssertEqual(left, 3, accuracy: 0.001, "and keeps its end")
        clocks.advance(3)
        _ = await q.submit(body: eventBody("after"), generation: q.generationToken())
        let next = await q.pauseRemainingForTests()
        XCTAssertEqual(next, 15, accuracy: 0.001, "and its step")
        await q.stop()

        try FileManager.default.removeItem(at: file)
        try store(entries(["b"], at: clocks.wall), at: file)
        let retry = ScriptedSender(fallback: .success(.status(503, retryAfter: "120")))
        let r = queue(retry)
        await r.start()
        try await r.clear()
        let kind = await r.pauseKindForTests()
        XCTAssertEqual(kind, .retryAfter)
        let remaining = await r.pauseRemainingForTests()
        XCTAssertEqual(remaining, 120, accuracy: 0.001)
        _ = await r.submit(body: eventBody("raised after"), generation: r.generationToken())
        let sends = await retry.count
        XCTAssertEqual(sends, 2, "an online send still goes out once; the queue waits")
        await r.stop()
    }

    func testClearLiftsNetworkAndConfigurationPauses() async throws {
        try store(entries(["a"], at: clocks.wall), at: file)
        let sender = ScriptedSender(fallback: .failure(URLError(.notConnectedToInternet)))
        let q = queue(sender)
        await q.start()
        clocks.advance(5)
        await q.start()
        let network = await q.pauseRemainingForTests()
        XCTAssertEqual(network, 15, accuracy: 0.001)
        try await q.clear()
        let lifted = await q.pauseKindForTests()
        XCTAssertNil(lifted)
        _ = await q.submit(body: eventBody("after"), generation: q.generationToken())
        let restarted = await q.pauseRemainingForTests()
        XCTAssertEqual(restarted, 5, accuracy: 0.001, "the network ladder starts over")
        await q.stop()

        try FileManager.default.removeItem(at: file)
        try store(entries(["b"], at: clocks.wall), at: file)
        let refused = ScriptedSender(fallback: .success(.status(401)))
        let c = queue(refused)
        await c.start()
        clocks.advance(60)
        await c.start()
        let configuration = await c.pauseRemainingForTests()
        XCTAssertEqual(configuration, 120, accuracy: 0.001)
        try await c.clear()
        let none = await c.pauseKindForTests()
        XCTAssertNil(none)
        _ = await c.submit(body: eventBody("after"), generation: c.generationToken())
        let again = await c.pauseRemainingForTests()
        XCTAssertEqual(again, 60, accuracy: 0.001, "the configuration ladder starts over")
        await c.stop()
    }

    // MARK: - Summaries and sends in flight

    func testPruneSummaryFoundBeforeClearIsReportedAtClear() async throws {
        let fault = ClearWriteFault()
        let old = clocks.wall.addingTimeInterval(-8 * 86_400)
        try store(entries(["old"], at: old) + entries(["fresh"], at: clocks.wall), at: file)
        let q = queue(ScriptedSender(), write: { try fault.write($0, to: $1) })
        fault.fails = true
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 1)
        XCTAssertFalse(sink.reports.contains { if case .dropped = $0 { return true }; return false },
                       "held until the removal is on disk")
        fault.fails = false
        try await q.clear()
        XCTAssertTrue(sink.reports.contains(.dropped(.expired, count: 1)), "\(sink.reports)")
        await q.stop()
    }

    func testClearDuringSendIgnoresTheAnswer() async throws {
        try store(entries(["a"], at: clocks.wall), at: file)
        let gate = HeldSender()
        let clocks = clocks
        let q = OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) }, report: sink.add,
            clock: { clocks.mono }, monitorFactory: { nil }, send: { try await gate.send($0) })
        let drain = Task { await q.flush() }
        await eventually("the send is on the wire") { await gate.waiting == 1 }
        try await q.clear()
        await gate.release(.success(.status(503)))
        await drain.value
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 0, "the answer cannot bring the entry back")
        XCTAssertEqual(try storedCount(file), 0)
        let kind = await q.pauseKindForTests()
        XCTAssertNil(kind, "the answer of a cleared send sets no pause")
        await q.stop()
    }

    // MARK: - WRIMP

    func testClearQueueDoesNotTouchWrimp() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.visibleImpressionDelivery.stop()
        await sdk.offlineEventQueue.stop()
        EventQueueRegistry.rootOverrideForTests = fixture.root
        let store = try XCTUnwrap(sdk.visibleImpressionDelivery.store)
        let scope = sdk.impressionScope
        try store.insert(.init(id: UUID(), scope: scope, campaignId: "modal", contentId: "content",
                               urls: ["http://127.0.0.1:1/visible"]))
        let queue = sdk.offlineEventQueue
        let reservation = await queue.reserve(body: eventBody("queued"), generation: queue.generationToken())
        XCTAssertNotNil(reservation)
        let pending = await sdk.pendingDeliveries()
        XCTAssertEqual(pending, 1, "a pending WRIMP is not counted")

        try await sdk.clearQueue()

        XCTAssertEqual(store.entries.count, 1)
        XCTAssertTrue(store.protects(scope: scope, campaignId: "modal"), "24-hour protection stays")
        XCTAssertEqual(VisibleImpressionStore(fileURL: store.fileURL).entries.count, 1)
        let after = await sdk.pendingDeliveries()
        XCTAssertEqual(after, 0)
        withExtendedLifetime(fixture) {}
    }

    func testWrimpPerUrlProgressSurvivesRestart() async throws {
        let url = root.appendingPathComponent("queue.json")
        let store = VisibleImpressionStore(fileURL: url)
        let id = UUID()
        try store.insert(.init(id: id, scope: "A", campaignId: "c", contentId: "content", urls: ["u1", "u2"]))
        let delivery = VisibleImpressionDelivery(send: { value in
            if value == "u2" { throw URLError(.notConnectedToInternet) }
        }, retryable: { _ in true }, sleep: { _ in }, store: store,
           retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) })
        await delivery.resumePending()
        await delivery.stop()
        let restored = VisibleImpressionStore(fileURL: url)
        XCTAssertEqual(restored.entries.map(\.id), [id])
        XCTAssertEqual(restored.entries.first?.urls, ["u2"], "u1 is not sent again after a restart")
        XCTAssertTrue(restored.protects(scope: "A", campaignId: "c"))
    }
}

/// Holds each send until the test releases it.
private actor HeldSender {
    private var pending: [CheckedContinuation<Result<EventDeliveryResponse, Error>, Never>] = []
    var waiting: Int { pending.count }

    func send(_ entry: OfflineEventQueue.Entry) async throws -> EventDeliveryResponse {
        let result = await withCheckedContinuation { pending.append($0) }
        return try result.get()
    }

    func release(_ result: Result<EventDeliveryResponse, Error>) {
        guard !pending.isEmpty else { return }
        pending.removeFirst().resume(returning: result)
    }
}

/// Refuses queue writes while `fails` is set.
private final class ClearWriteFault: @unchecked Sendable {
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
