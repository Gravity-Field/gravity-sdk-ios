import XCTest
@testable import GravitySDK

final class OfflineQueueSendTimeTests: XCTestCase {
    private var root: URL!
    private var file: URL { root.appendingPathComponent("events.json") }
    private let clocks = TestClocks()
    private let sink = QueueReportSink()
    private var queues: [OfflineEventQueue] = []

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for queue in queues { await queue.stop() }
        try? FileManager.default.removeItem(at: root)
    }

    private func queue(_ sender: SendTimeSender, settings: OfflineQueueConfiguration) throws -> OfflineEventQueue {
        try Data("[]".utf8).write(to: file)
        let clocks = clocks
        let q = OfflineEventQueue(fileURL: file, settings: { settings.value }, now: { clocks.wall },
            jitter: { 0.5 }, retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) },
            report: sink.add, clock: { clocks.mono }, monitorFactory: { nil },
            paceSleep: { clocks.advance(Double($0) / 1_000_000_000) }, send: { try await sender.send($0) })
        queues.append(q)
        return q
    }

    private func enqueue(_ name: String, in q: OfflineEventQueue) async throws {
        let reservation = await q.reserve(body: eventBody(name), generation: q.generationToken())
        await q.release(try XCTUnwrap(reservation))
    }

    private func stored() throws -> [OfflineEventQueue.Entry] {
        try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
    }

    private func assertPause(_ q: OfflineEventQueue, _ kind: EventQueuePause.Kind?, _ remaining: TimeInterval,
                             file: StaticString = #filePath, line: UInt = #line) async {
        let actualKind = await q.pauseKindForTests()
        let actualRemaining = await q.pauseRemainingForTests()
        XCTAssertEqual(actualKind, kind, file: file, line: line)
        XCTAssertEqual(actualRemaining, remaining, accuracy: 0.001, file: file, line: line)
    }

    private var rejected: [QueueReport] {
        sink.reports.filter { if case .dropped(.rejected, _, _, _) = $0 { return true }; return false }
    }

    func testLateOnlineSuccessCannotLiftANewerPauseOrConvictItsEntry() async throws {
        for mode in ["queued", "disabled", "oversized", "evicted", "equal"] {
            for status in [403, 500] {
                let config = OfflineQueueConfiguration()
                config.value = try OfflineQueueSettings(enabled: mode != "disabled", maxEntries: mode == "evicted" ? 1 : 500)
                let sender = SendTimeSender(held: ["N"], statuses: ["A": status])
                let q = try queue(sender, settings: config)
                let start = clocks.mono
                let body = mode == "oversized"
                    ? Data("{\"data\":[{\"name\":\"N\"}],\"padding\":\"\(String(repeating: "x", count: 65_536))\"}".utf8)
                    : eventBody("N")
                let online = Task { await q.submit(body: body, generation: q.generationToken()) }
                await eventually { await sender.isWaiting("N") }
                if mode != "equal" { clocks.advance(1) }
                if mode == "disabled" { config.value = OfflineQueueSettings() }
                try await enqueue("A", in: q)
                await q.start()
                await assertPause(q, status == 403 ? .configuration : .server, status == 403 ? 60 : 5)
                clocks.advance(1)
                await sender.release("N", .success(.ok()))
                let result = await online.value
                if mode == "evicted" { XCTAssertNil(result) } else { XCTAssertNotNil(result) }
                await eventually { await q.isIdleForTests() }
                let evidence = await q.configurationEvidenceForTests()
                XCTAssertEqual(evidence.deliveredAt, start, mode)
                XCTAssertEqual(try stored().map(sendTimeName), ["A"], mode)
                await assertPause(q, status == 403 ? .configuration : .server, status == 403 ? 59 : 4)
                let left = await q.pauseRemainingForTests()
                clocks.advance(left)
                await q.start()
                await assertPause(q, status == 403 ? .configuration : .server, status == 403 ? 120 : 15)
                XCTAssertEqual(try stored().map(sendTimeName), ["A"], mode)
                XCTAssertEqual(try stored().map(\.attempts), [status == 403 ? 0 : 2])
                XCTAssertEqual(rejected, [])
                await q.stop()
            }
        }
    }

    func testLateQueuedSuccessKeepsThePauseLaddersAndReportedIncident() async throws {
        for status in [403, 500] {
            let config = OfflineQueueConfiguration()
            let sender = SendTimeSender(held: ["N"], statuses: ["A": status, "B": 500])
            let q = try queue(sender, settings: config)
            try await enqueue("N", in: q)
            let start = clocks.mono
            let drain = Task { await q.start() }
            await eventually { await sender.isWaiting("N") }
            clocks.advance(1)
            _ = await q.submit(body: eventBody("A"), generation: q.generationToken())
            clocks.advance(1)
            await sender.release("N", .success(.ok()))
            await drain.value
            await assertPause(q, status == 403 ? .configuration : .server, status == 403 ? 59 : 4)
            let evidence = await q.configurationEvidenceForTests()
            XCTAssertEqual(evidence.deliveredAt, start)
            if status == 500 {
                clocks.advance(1)
                _ = await q.submit(body: eventBody("B"), generation: q.generationToken())
                XCTAssertEqual(sink.reports.filter { if case .serverIncident = $0 { return true }; return false }.count, 1)
            }
            let left = await q.pauseRemainingForTests()
            clocks.advance(left)
            await q.start()
            await assertPause(q, status == 403 ? .configuration : .server, status == 403 ? 120 : 15)
            XCTAssertTrue(try stored().contains { sendTimeName($0) == "A" })
            XCTAssertEqual(rejected, [])
            await q.stop()
        }
    }

    func testOutOfOrderSuccessesKeepTheNewestSendTimeAsEvidence() async throws {
        let sender = SendTimeSender(held: ["older", "newer"])
        let q = try queue(sender, settings: OfflineQueueConfiguration())
        let older = Task { await q.submit(body: eventBody("older"), generation: q.generationToken()) }
        await eventually { await sender.isWaiting("older") }
        clocks.advance(1)
        let newestStart = clocks.mono
        let newer = Task { await q.submit(body: eventBody("newer"), generation: q.generationToken()) }
        await eventually { await sender.isWaiting("newer") }
        clocks.advance(1)
        await sender.release("newer", .success(.ok()))
        _ = await newer.value
        var evidence = await q.configurationEvidenceForTests()
        XCTAssertEqual(evidence.deliveredAt, newestStart)
        clocks.advance(1)
        await sender.release("older", .success(.ok()))
        _ = await older.value
        evidence = await q.configurationEvidenceForTests()
        XCTAssertEqual(evidence.deliveredAt, newestStart, "an older request's late reply cannot replace newer evidence")
    }

    func testSlowSuccessIsAlreadyOutsideTheEvidenceWindowWhenItArrives() async throws {
        let sender = SendTimeSender(held: ["N"], statuses: ["A": 403])
        let q = try queue(sender, settings: OfflineQueueConfiguration())
        try await enqueue("A", in: q)
        await q.start()
        clocks.advance(1)
        let start = clocks.mono
        let online = Task { await q.submit(body: eventBody("N"), generation: q.generationToken()) }
        await eventually { await sender.isWaiting("N") }
        clocks.advance(601)
        await sender.release("N", .success(.ok()))
        _ = await online.value
        let evidence = await q.configurationEvidenceForTests()
        XCTAssertEqual(evidence.deliveredAt, start)
        await q.start()
        await assertPause(q, .configuration, 120)
        XCTAssertEqual(try stored().map(sendTimeName), ["A"])
        XCTAssertEqual(rejected, [])
    }

    func testAnEvictedOnlineServerFailureStillPausesAndReports() async throws {
        for local in [false, true] {
            let config = OfflineQueueConfiguration()
            config.value = try OfflineQueueSettings(maxEntries: 1)
            let sender = SendTimeSender(held: ["evicted"])
            let q = try queue(sender, settings: config)
            let online = Task { await q.submit(body: eventBody("evicted"), generation: q.generationToken()) }
            await eventually { await sender.isWaiting("evicted") }
            clocks.advance(1)
            try await enqueue("kept", in: q)
            await sender.release("evicted", local ? .failure(NetworkError.invalidResponse) : .success(.status(500)))
            let result = await online.value
            XCTAssertNil(result)
            await assertPause(q, .server, 5)
            XCTAssertEqual(try stored().map(sendTimeName), ["kept"])
            XCTAssertEqual(try stored().map(\.attempts), [0])
            let state = await q.configurationEvidenceForTests()
            XCTAssertTrue(state.marks.isEmpty)
            XCTAssertNil(state.deliveredAt)
            XCTAssertTrue(sink.reports.contains(local ? .localFailure(type: "NetworkError.invalidResponse")
                : .serverIncident(status: 500, retryAfter: nil)))
            await q.stop()
        }
    }

    func testAnEvictedOnlineDeliveryRecordsEvidenceAndRespectsThePauseKind() async throws {
        for status in [403, 500, 503] {
            let config = OfflineQueueConfiguration()
            let sender = SendTimeSender(held: ["evicted"], statuses: ["old": status])
            let q = try queue(sender, settings: config)
            try await enqueue("old", in: q)
            await q.flush()
            clocks.advance(1)
            let start = clocks.mono
            let online = Task { await q.submit(body: eventBody("evicted"), generation: q.generationToken()) }
            await eventually { await sender.isWaiting("evicted") }
            config.value = try OfflineQueueSettings(maxEntries: 1)
            clocks.advance(1)
            try await enqueue("kept", in: q)
            clocks.advance(1)
            await sender.release("evicted", .success(.ok()))
            let result = await online.value
            XCTAssertNil(result, "eviction keeps the caller's previous response semantics")
            let state = await q.configurationEvidenceForTests()
            XCTAssertEqual(state.deliveredAt, start)
            XCTAssertTrue(state.marks.isEmpty)
            await assertPause(q, status == 503 ? .server : nil, status == 503 ? 2 : 0)
            XCTAssertEqual(try stored().map(sendTimeName), ["kept"])
            await q.stop()
        }
    }

    func testClearStillIgnoresAnInflightOnlineAnswer() async throws {
        for status in [200, 500] {
            let sender = SendTimeSender(held: ["N"])
            let q = try queue(sender, settings: OfflineQueueConfiguration())
            let online = Task { await q.submit(body: eventBody("N"), generation: q.generationToken()) }
            await eventually { await sender.isWaiting("N") }
            try await q.clear()
            await sender.release("N", .success(.status(status)))
            let result = await online.value
            XCTAssertNil(result)
            let state = await q.configurationEvidenceForTests()
            XCTAssertTrue(state.marks.isEmpty)
            XCTAssertNil(state.deliveredAt)
            await assertPause(q, nil, 0)
            XCTAssertEqual(try stored(), [])
            XCTAssertFalse(sink.reports.contains { if case .serverIncident = $0 { return true }; return false })
            await q.stop()
        }
    }
}

private func sendTimeName(_ entry: OfflineEventQueue.Entry) -> String {
    let json = (try? JSONSerialization.jsonObject(with: entry.body)) as? [String: Any]
    return (json?["data"] as? [[String: Any]])?.first?["name"] as? String ?? ""
}

private actor SendTimeSender {
    private let held: Set<String>
    private let statuses: [String: Int]
    private var pending: [String: CheckedContinuation<Result<EventDeliveryResponse, Error>, Never>] = [:]

    init(held: Set<String>, statuses: [String: Int] = [:]) {
        self.held = held
        self.statuses = statuses
    }

    func isWaiting(_ name: String) -> Bool { pending[name] != nil }
    func send(_ entry: OfflineEventQueue.Entry) async throws -> EventDeliveryResponse {
        let name = sendTimeName(entry)
        guard held.contains(name) else { return .status(statuses[name] ?? 200) }
        let response = await withCheckedContinuation { pending[name] = $0 }
        return try response.get()
    }
    func release(_ name: String, _ result: Result<EventDeliveryResponse, Error>) {
        pending.removeValue(forKey: name)?.resume(returning: result)
    }
}
