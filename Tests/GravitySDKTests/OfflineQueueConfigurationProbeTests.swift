import XCTest
@testable import GravitySDK

final class OfflineQueueConfigurationProbeTests: XCTestCase {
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

    private func queue(_ sender: ConfigurationProbeSender,
                       settings: OfflineQueueConfiguration? = nil,
                       report: (@Sendable (QueueReport) -> Void)? = nil,
                       write: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }) -> OfflineEventQueue {
        makeQueue(settings: settings, report: report, write: write) { await sender.send($0) }
    }

    private func makeQueue(settings: OfflineQueueConfiguration? = nil,
                           report: (@Sendable (QueueReport) -> Void)? = nil,
                           write: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) },
                           retrySleep: @escaping @Sendable (UInt64) async throws -> Void = { _ in try await Task.sleep(nanoseconds: endlessPause) },
                           send: @escaping OfflineEventQueue.Sender) -> OfflineEventQueue {
        let clocks = clocks
        let q = OfflineEventQueue(fileURL: file, settings: { settings?.value ?? OfflineQueueSettings() },
            now: { clocks.wall }, jitter: { 0.5 },
            retrySleep: retrySleep, report: report ?? sink.add,
            clock: { clocks.mono }, monitorFactory: { nil },
            paceSleep: { clocks.advance(Double($0) / 1_000_000_000) }, write: write, send: send)
        queues.append(q)
        return q
    }

    private func seed(_ names: [String]) throws {
        let entries = names.map { OfflineEventQueue.Entry(id: UUID(), createdAt: clocks.wall, body: eventBody($0)) }
        try JSONEncoder().encode(entries).write(to: file)
    }

    private func storedNames() throws -> [String] {
        try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file)).map { probeName($0) }
    }

    private func assertState(_ q: OfflineEventQueue, pending: Int, pause: EventQueuePause.Kind? = nil,
                             remaining: TimeInterval = 0, file: StaticString = #filePath, line: UInt = #line) async {
        let count = await q.pendingCount()
        let kind = await q.pauseKindForTests()
        let left = await q.pauseRemainingForTests()
        XCTAssertEqual(count, pending, file: file, line: line)
        XCTAssertEqual(kind, pause, file: file, line: line)
        XCTAssertEqual(left, remaining, accuracy: 0.001, file: file, line: line)
    }

    private var drops: [QueueReport] {
        sink.reports.filter { if case .dropped = $0 { return true }; return false }
    }

    func testBadEventFirstIsSkippedThenDropped() async throws {
        try seed(["A", "B", "C"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["A": [403, 403]])
        let q = queue(sender)
        await q.start()
        await assertState(q, pending: 3, pause: .configuration, remaining: 60)
        XCTAssertEqual(sink.reports, [.configurationPause(status: 403)])
        clocks.advance(60)
        await q.start()
        let sent = await sender.sent
        XCTAssertEqual(sent, ["A", "B", "C", "A"])
        await assertState(q, pending: 0)
        XCTAssertEqual(drops, [.dropped(.rejected, count: 1, status: 403, errors: ["HTTP 403"])])
        XCTAssertEqual(sink.reports.filter { if case .configurationPause = $0 { return true }; return false }.count, 1)
    }

    func testGeneralRefusalDropsNothing() async throws {
        let sender = ConfigurationProbeSender(clocks, statuses: [:])
        let q = queue(sender)
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("before-1"), generation: q.generationToken())
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("before-2"), generation: q.generationToken())
        for name in ["A", "B", "C"] {
            let value = await q.reserve(body: eventBody(name), generation: q.generationToken())
            let reservation = try XCTUnwrap(value)
            await q.release(reservation)
        }
        await sender.setFallback(403)
        await q.start()
        for (index, delay) in [60.0, 120, 300, 900].enumerated() {
            await assertState(q, pending: 3, pause: .configuration, remaining: delay)
            XCTAssertEqual(drops, [])
            if index == 3 { await sender.setFallback(200) }
            clocks.advance(delay)
            await q.start()
        }
        let sent = await sender.sent
        XCTAssertEqual(sent, ["before-1", "before-2", "A", "B", "C", "A", "A", "B", "C"])
        await assertState(q, pending: 0)
        XCTAssertEqual(drops, [])
    }

    func testSingleEntryWaitsUntilAnotherEventIsDelivered() async throws {
        try seed(["A"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["A": [404, 404]])
        let q = queue(sender)
        await q.flush()
        await assertState(q, pending: 1, pause: .configuration, remaining: 60)
        XCTAssertEqual(drops, [])
        clocks.advance(0.000_1)
        let online = await q.submit(body: eventBody("N"), generation: q.generationToken())
        XCTAssertNotNil(online)
        await assertState(q, pending: 1)
        await q.flush()
        await assertState(q, pending: 0)
        XCTAssertEqual(drops, [.dropped(.rejected, count: 1, status: 404, errors: ["HTTP 404"])])
    }

    func testOnlyEventSuccessIsEvidence() async throws {
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        server.setResponseHandler { _ in .init(json: ["campaigns": []]) }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        sdk.setUser(userId: "probe-user", sessionId: "probe-session")
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        try seed(["A"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["A": [403, 403]])
        let q = queue(sender)
        sdk.offlineEventQueue = q
        await q.start()
        let repository = GravityRepository(urlSession: URLSession(configuration: .ephemeral))
        defer { repository.invalidateAndCancel() }
        let page = PageContext(type: .other, data: [], location: "/probe")
        _ = await repository.visit(pageContext: page, options: Options(), customerUser: nil)
        _ = await repository.chooseByCampaignIdWithDetails(campaignId: "c", options: Options(),
            contentSettings: ContentSettings(), pageContext: page)
        await eventually { await q.isIdleForTests() }
        XCTAssertEqual(server.recorded.filter { $0.path.hasSuffix("/visit") }.count, 1)
        XCTAssertEqual(server.recorded.filter { $0.path.hasSuffix("/choose") }.count, 1)
        clocks.advance(60)
        await q.start()
        await assertState(q, pending: 1, pause: .configuration, remaining: 120)
        XCTAssertEqual(drops, [])
        await q.stop()
        withExtendedLifetime(fixture) {}
    }

    func testOnlineRefusalQueuesWithMark() async throws {
        try seed(["A"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["A": [403, 403], "N": [403, 403]])
        let q = queue(sender)
        await q.flush()
        let end = clocks.mono + (await q.pauseRemainingForTests())
        clocks.advance(0.000_1)
        let result = await q.submit(body: eventBody("N"), generation: q.generationToken())
        XCTAssertNil(result)
        let left = await q.pauseRemainingForTests()
        XCTAssertEqual(clocks.mono + left, end)
        XCTAssertEqual(try storedNames(), ["A", "N"])
        let evidence = await q.configurationEvidenceForTests()
        XCTAssertEqual(evidence.marks.count, 2, "both first refusals have marks")
        XCTAssertEqual(drops, [])
        // An online refusal is marked too: with all entries marked the oldest is retried.
        clocks.advance(left)
        await q.flush()
        let sent = await sender.sent
        XCTAssertEqual(sent, ["A", "N", "A"])
        await assertState(q, pending: 2, pause: .configuration, remaining: 120)
    }

    func testOnlineDeliveryEndsConfigurationPause() async throws {
        try seed(["A"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["A": [403, 403]])
        let q = queue(sender)
        await q.start()
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        await eventually { await q.isIdleForTests() }
        await assertState(q, pending: 0)
        let sent = await sender.sent
        XCTAssertEqual(sent, ["A", "N", "A"], "online delivery wakes the paused queue")
        XCTAssertEqual(drops, [.dropped(.rejected, count: 1, status: 403, errors: ["HTTP 403"])])
    }

    func testFlappingServer() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        server.setResponseHandler { _ in .init(json: [:]) }
        let clocks = clocks
        let repository = GravityRepository(urlSession: URLSession(configuration: .ephemeral),
            errorReportLimiter: ErrorReportLimiter(now: { clocks.mono }),
            errorEndpoint: URL(string: server.url + "/error")!)
        defer { repository.invalidateAndCancel() }
        let reports = TestRequestRecorder<Task<Void, Never>>()
        let sink = sink
        try seed(["A", "B", "C", "D", "E"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["A": [403, 403], "D": [403, 403]])
        let q = queue(sender, report: {
            sink.add($0)
            if let task = repository.reportEventQueue($0) { reports.append(task) }
        })
        await q.start()
        await assertState(q, pending: 5, pause: .configuration, remaining: 60)
        for task in reports.values { await task.value }
        clocks.advance(60)
        await q.start()
        await assertState(q, pending: 3, pause: .configuration, remaining: 60)
        for task in reports.values { await task.value }
        clocks.advance(60)
        await q.start()
        await assertState(q, pending: 0)
        for task in reports.values { await task.value }
        let sent = await sender.sent
        let delivered = await sender.delivered
        XCTAssertEqual(sent, ["A", "B", "C", "D", "E", "A", "D"])
        XCTAssertEqual(delivered, ["B", "C", "E"])
        XCTAssertEqual(drops, [.dropped(.rejected, count: 2, status: 403, errors: ["HTTP 403"])])
        XCTAssertEqual(sink.reports.filter { if case .configurationPause = $0 { return true }; return false }.count, 2)
        let messages = server.recorded.filter { $0.path == "/error" }.compactMap { $0.body["message"] as? String }
        XCTAssertEqual(messages.filter { $0.contains("refused by configuration") }.count, 1,
                       "the repository admits ConfigurationPause once per launch")
        withExtendedLifetime(fixture) {}
    }

    func testStaleEvidenceDoesNotConvict() async throws {
        try seed(["A"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["A": [403, 403]])
        let q = queue(sender)
        await q.flush()
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("B"), generation: q.generationToken())
        clocks.advance(601)
        await q.flush()
        await assertState(q, pending: 1, pause: .configuration, remaining: 60)
        XCTAssertEqual(drops, [])
    }

    func testEvidenceBeforeLatestRefusalDoesNotConvict() async throws {
        try seed(["A"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["A": [403, 403, 403]])
        let q = queue(sender)
        await q.flush()
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("B"), generation: q.generationToken())
        clocks.advance(601)
        await q.flush() // overwrites the mark after the old success
        clocks.mono -= 602 // even if the clock moves back inside the evidence window
        await q.flush()
        let count = await q.pendingCount()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(drops, [])
    }

    func testOnlineDeliveryKeepsRetryAfterPause() async throws {
        try seed(["A"])
        let q = makeQueue { entry in
            if probeName(entry) == "A" { return .status(503, retryAfter: "120") }
            return .ok()
        }
        await q.flush()
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        await assertState(q, pending: 1, pause: .retryAfter, remaining: 120)
    }

    func testLocalExceptionUsesPersonalRetryWithoutAnotherReport() async throws {
        try seed(["X", "A"])
        let sender = ScriptedSender([.failure(NetworkError.invalidURL("invalid")), .success(.ok()),
                                     .failure(NetworkError.invalidURL("invalid"))])
        let clocks = clocks
        let q = makeQueue { entry in
            clocks.advance(1)
            return try await sender.send(entry)
        }
        await q.start()
        await assertState(q, pending: 2, pause: .server, remaining: 5)
        clocks.advance(5)
        await q.start()
        await assertState(q, pending: 1)
        XCTAssertEqual(sink.reports, [.localFailure(type: "NetworkError.invalidURL")])
        let evidence = await q.configurationEvidenceForTests()
        XCTAssertEqual(evidence.marks.values.first?.kind, .local)
        XCTAssertEqual(evidence.marks.values.first?.retryAt, clocks.mono + 5)
    }

    func testPoisonServerFailureRetriesOnItsOwnSchedule() async throws {
        try seed(["X", "A", "B", "C"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["X": Array(repeating: 500, count: 8)])
        let q = queue(sender)
        await q.start()
        await assertState(q, pending: 4, pause: .server, remaining: 5)
        clocks.advance(5)
        await q.start()
        await assertState(q, pending: 1)
        let sent = await sender.sent
        XCTAssertEqual(sent, ["X", "A", "B", "C", "X"])
        var stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
        XCTAssertEqual(stored.map(\.attempts), [2])
        let count = await sender.sent.count
        await q.start()
        let waiting = await sender.sent.count
        XCTAssertEqual(waiting, count, "the entry waits for its own deadline")
        for delay in [5.0, 15, 45] {
            clocks.advance(delay)
            await q.start()
            await assertState(q, pending: 1)
        }
        stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
        XCTAssertEqual(stored.map(\.attempts), [5], "personal failures still count")
        XCTAssertEqual(sink.reports, [], "queued server failures, including personal ones, are silent")
        clocks.advance(601)
        await q.start()
        await assertState(q, pending: 1, pause: .server, remaining: 5)
    }

    func testGeneralOverloadDropsNothingAndKeepsPausesAfterOnlineDelivery() async throws {
        let sender = ConfigurationProbeSender(clocks, statuses: [:])
        let q = queue(sender)
        for name in ["before-1", "before-2"] {
            clocks.advance(0.000_1)
            _ = await q.submit(body: eventBody(name), generation: q.generationToken())
        }
        for name in ["A", "B", "C"] {
            let reservation = await q.reserve(body: eventBody(name), generation: q.generationToken())
            await q.release(try XCTUnwrap(reservation))
        }
        await sender.setFallback(503)
        await q.start()
        for delay in [5.0, 15, 45] {
            await assertState(q, pending: 3, pause: .server, remaining: delay)
            XCTAssertEqual(drops, [])
            await sender.setFallback(200)
            clocks.advance(0.000_1)
            _ = await q.submit(body: eventBody("online"), generation: q.generationToken())
            await assertState(q, pending: 3, pause: .server, remaining: delay - 1)
            let evidence = await q.configurationEvidenceForTests()
            XCTAssertTrue(evidence.marks.isEmpty, "503 never creates a refusal mark")
            await sender.setFallback(503)
            if delay == 45 {
                let stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
                XCTAssertEqual(stored.map(\.attempts), [3, 0, 0])
                await sender.setFallback(200)
            }
            clocks.advance(delay - 1)
            await q.start()
        }
        await assertState(q, pending: 0)
        let sent = await sender.sent
        XCTAssertEqual(sent, ["before-1", "before-2", "A", "online", "A", "online", "A", "online", "A", "B", "C"])
    }

    func testFlappingServerFailuresKeepPoisonEntries() async throws {
        try seed(["A", "B", "C", "D", "E"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["A": [500, 500], "D": [500, 500]])
        let q = queue(sender)
        await q.start()
        await assertState(q, pending: 5, pause: .server, remaining: 5)
        clocks.advance(5)
        await q.start()
        await assertState(q, pending: 3, pause: .server, remaining: 5)
        clocks.advance(5)
        await q.start()
        await assertState(q, pending: 2)
        let sent = await sender.sent
        let delivered = await sender.delivered
        XCTAssertEqual(sent, ["A", "B", "C", "D", "E", "A", "D"])
        XCTAssertEqual(delivered, ["B", "C", "E"])
        XCTAssertEqual(try storedNames(), ["A", "D"])
        XCTAssertEqual(sink.reports, [])
    }

    func testOnlineDeliveryEndsServerPause() async throws {
        try seed(["A"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["A": [500, 500]])
        let q = queue(sender)
        await q.start()
        await assertState(q, pending: 1, pause: .server, remaining: 5)
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        await eventually { await q.isIdleForTests() }
        await assertState(q, pending: 1)
        let sent = await sender.sent
        XCTAssertEqual(sent, ["A", "N", "A"])
    }

    func testSandwichUsesTheCurrentFailureKind() async throws {
        for (first, second) in [(500, 403), (403, 500), (501, 505), (600, 600)] {
            try seed(["X"])
            let sender = ConfigurationProbeSender(clocks, statuses: ["X": [first, second]])
            let q = queue(sender)
            await q.flush()
            clocks.advance(0.000_1)
            _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
            await q.flush()
            await assertState(q, pending: second == 403 ? 0 : 1)
            if second != 403 {
                let stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
                XCTAssertEqual(stored.map(\.attempts), [first == 403 ? 1 : 2])
            }
            await q.stop()
        }
    }

    func testConfigurationFailureEndsStickyPersonalStateUntilAnotherDelivery() async throws {
        try seed(["X"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["X": [500, 500, 403, 500, 500]])
        let q = queue(sender)
        await q.flush()
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        await q.flush() // first personal failure
        clocks.advance(5)
        await q.flush() // 403 without another delivery: strict sandwich no longer holds
        await assertState(q, pending: 1, pause: .configuration, remaining: 60)
        let refused = await q.configurationEvidenceForTests()
        XCTAssertEqual(refused.marks.values.first?.kind, .configuration)
        XCTAssertEqual(refused.marks.values.first?.personalStep, 1)
        XCTAssertNil(refused.marks.values.first?.retryAt)
        await q.flush() // a subsequent 500 needs fresh evidence after that configuration mark
        await assertState(q, pending: 1, pause: .server, remaining: 5)
        let waiting = await q.configurationEvidenceForTests()
        XCTAssertEqual(waiting.marks.values.first?.personalStep, 1)
        XCTAssertNil(waiting.marks.values.first?.retryAt)
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("M"), generation: q.generationToken())
        await q.flush()
        await assertState(q, pending: 1)
        let personal = await q.configurationEvidenceForTests()
        XCTAssertEqual(personal.marks.values.first?.kind, .server)
        XCTAssertEqual(personal.marks.values.first?.personalStep, 2)
        XCTAssertEqual(personal.marks.values.first?.retryAt, clocks.mono + 15)
    }

    func testLocalBudgetDropStillReportsTheDeviceFailure() async throws {
        let entry = OfflineEventQueue.Entry(id: UUID(), createdAt: clocks.wall, body: eventBody("X"),
            attempts: 9, firstServerFailureAt: clocks.wall.addingTimeInterval(-25 * 3600))
        try JSONEncoder().encode([entry]).write(to: file)
        let q = makeQueue { _ in throw NetworkError.invalidResponse }
        await q.flush()
        await assertState(q, pending: 0)
        XCTAssertEqual(sink.reports, [.localFailure(type: "NetworkError.invalidResponse"),
            .dropped(.retryBudget, count: 1, errors: ["NetworkError.invalidResponse"])])
    }

    func testPersonalLocalBudgetDropReportsTheLocalFailureAndDropSummary() async throws {
        let entry = OfflineEventQueue.Entry(id: UUID(), createdAt: clocks.wall, body: eventBody("X"),
            attempts: 7, firstServerFailureAt: clocks.wall.addingTimeInterval(-25 * 3600))
        try JSONEncoder().encode([entry]).write(to: file)
        let clocks = clocks
        let q = makeQueue { entry in
            clocks.advance(1)
            if probeName(entry) == "X" { throw NetworkError.invalidResponse }
            return .ok()
        }
        await q.flush()
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        await q.flush()
        clocks.advance(5)
        await q.flush()
        await assertState(q, pending: 0)
        XCTAssertEqual(sink.reports, [.localFailure(type: "NetworkError.invalidResponse"),
            .localFailure(type: "NetworkError.invalidResponse"),
            .dropped(.retryBudget, count: 1, errors: ["NetworkError.invalidResponse"])],
            "the personal retry is silent until it drops the entry by the budget")
    }

    func testEveryOverloadStatusKeepsQueueWideBackpressure() async throws {
        for status in [408, 429, 502, 503, 504, 520, 521, 522, 523, 524, 525, 526, 527, 530] {
            try seed(["A", "B"])
            let sender = ConfigurationProbeSender(clocks, statuses: ["A": [status]])
            let q = queue(sender)
            await q.flush()
            clocks.advance(0.000_1)
            _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
            await assertState(q, pending: 2, pause: .server, remaining: 4)
            let evidence = await q.configurationEvidenceForTests()
            XCTAssertTrue(evidence.marks.isEmpty)
            await q.stop()
        }
    }

    func testOtherServerStatusesKeepPerEventProtection() async throws {
        for status in [500, 501, 505, 519, 528, 529, 531, 599] {
            try seed(["A"])
            let q = queue(ConfigurationProbeSender(clocks, statuses: ["A": [status]]))
            await q.flush()
            clocks.advance(0.000_1)
            _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
            await assertState(q, pending: 1)
            let evidence = await q.configurationEvidenceForTests()
            XCTAssertEqual(evidence.marks.count, 1)
            XCTAssertEqual(evidence.marks.values.first?.kind, .server)
            await q.stop()
        }
    }

    func testPartial503KeepsAgeOrderWithoutPersonalTimers() async throws {
        try seed(["A", "B", "C", "D", "E", "F"])
        let sender = ScriptedSender((0..<6).flatMap { _ in [.success(.status(503)), .success(.ok())] })
        let clocks = clocks
        let q = makeQueue { entry in
            clocks.advance(1)
            return try await sender.send(entry)
        }
        await q.start()
        for pending in (1...6).reversed() {
            await assertState(q, pending: pending, pause: .server, remaining: 5)
            let evidence = await q.configurationEvidenceForTests()
            XCTAssertTrue(evidence.marks.isEmpty)
            clocks.advance(5)
            await q.start()
        }
        await assertState(q, pending: 0)
        let names = await sender.sent.map(probeName)
        XCTAssertEqual(names, ["A", "A", "B", "B", "C", "C", "D", "D", "E", "E", "F", "F"])
        XCTAssertEqual(drops, [])
    }

    func testOverloadFlipsRunningPerEventPause() async throws {
        try seed(["A"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["A": [500], "overload": [503]])
        let q = queue(sender)
        await q.start()
        let end = clocks.mono + (await q.pauseRemainingForTests())
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("overload"), generation: q.generationToken())
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        let left = await q.pauseRemainingForTests()
        XCTAssertEqual(clocks.mono + left, end, "the overload keeps the running step and deadline")
        await assertState(q, pending: 2, pause: .server, remaining: 3)
        clocks.advance(3)
        await q.start()
        await assertState(q, pending: 0)
        await sender.setFallback(500)
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("new"), generation: q.generationToken())
        await assertState(q, pending: 1, pause: .server, remaining: 5,
                          file: #filePath, line: #line)
    }

    func testOverloadDuringConfigurationPauseBlocksOnlineRecoveryUntilItsDeadline() async throws {
        try seed(["A"])
        let sender = ConfigurationProbeSender(clocks,
            statuses: ["A": [403], "N": [503], "after": [403]])
        let q = queue(sender)
        await q.start()
        let deadline = clocks.mono + (await q.pauseRemainingForTests())
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("M"), generation: q.generationToken())
        await eventually { await q.isIdleForTests() }
        await assertState(q, pending: 2, pause: .configuration, remaining: 58)
        let remaining = await q.pauseRemainingForTests()
        XCTAssertEqual(clocks.mono + remaining, deadline, "the overload keeps the longer pause's end")
        let paused = await sender.sent
        XCTAssertEqual(paused, ["A", "N", "M"], "the online 2xx cannot wake a drain through overload")
        clocks.advance(58)
        await q.start()
        await assertState(q, pending: 0)
        let recovered = await sender.sent
        XCTAssertEqual(recovered, ["A", "N", "M", "N", "A"])
        XCTAssertEqual(drops, [])
        // The overload belongs only to the finished pause; a later ordinary pause is liftable.
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("after"), generation: q.generationToken())
        await assertState(q, pending: 1, pause: .configuration, remaining: 60)
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("probe"), generation: q.generationToken())
        await eventually { await q.isIdleForTests() }
        await assertState(q, pending: 0)
    }

    func testOverloadClearsPersonalDeadlineAndPreservesItsStep() async throws {
        try seed(["X"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["X": [500, 500, 503, 500]])
        let q = queue(sender)
        await q.flush()
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        await q.flush()
        let before = await q.configurationEvidenceForTests()
        let mark = try XCTUnwrap(before.marks.values.first)
        clocks.advance(5)
        await q.start() // X now answers 503 when its first personal deadline expires
        let overloaded = await q.configurationEvidenceForTests()
        XCTAssertEqual(overloaded.marks.values.first?.markedAt, mark.markedAt)
        XCTAssertEqual(overloaded.marks.values.first?.kind, mark.kind)
        XCTAssertEqual(overloaded.marks.values.first?.personalStep, 1)
        XCTAssertNil(overloaded.marks.values.first?.retryAt)
        await assertState(q, pending: 1, pause: .server, remaining: 5)
        clocks.advance(5)
        await q.start()
        await assertState(q, pending: 1)
        let retried = await q.configurationEvidenceForTests()
        XCTAssertEqual(retried.marks.values.first?.retryAt, clocks.mono + 15)
    }

    func testUnqueuedSendRecordsEvidence() async throws {
        for oversized in [false, true] {
            try seed(["A"])
            let config = OfflineQueueConfiguration()
            let sender = ConfigurationProbeSender(clocks, statuses: ["A": [403, 403]])
            let q = queue(sender, settings: config)
            await q.flush()
            if !oversized { config.value = try OfflineQueueSettings(enabled: false) }
            let body = oversized ? Data("{\"large\":\"\(String(repeating: "x", count: 65_536))\"}".utf8) : eventBody("N")
            clocks.advance(0.000_1)
            _ = await q.submit(body: body, generation: q.generationToken())
            await assertState(q, pending: 1)
            config.value = OfflineQueueSettings()
            await q.flush()
            await assertState(q, pending: 0)
            await q.stop()
        }
    }

    func testUnqueuedRefusalSetsNoPause() async throws {
        let config = OfflineQueueConfiguration()
        config.value = try OfflineQueueSettings(enabled: false)
        let q = queue(ConfigurationProbeSender(clocks, statuses: ["N": [403]]), settings: config)
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        await assertState(q, pending: 0)
        XCTAssertEqual(sink.reports, [.configurationRefused(status: 403)])
        let evidence = await q.configurationEvidenceForTests()
        XCTAssertTrue(evidence.marks.isEmpty)
        XCTAssertNil(evidence.deliveredAt)
    }

    func testMarkDiesWithItsEntry() async throws {
        for expiry in [true, false] {
            try seed(["A"])
            let config = OfflineQueueConfiguration()
            let q = queue(ConfigurationProbeSender(clocks, statuses: ["A": [403]]), settings: config)
            await q.flush()
            let marked = await q.configurationEvidenceForTests()
            XCTAssertEqual(marked.marks.count, 1)
            if expiry {
                clocks.advance(7 * 86_400)
                let pending = await q.pendingCount()
                XCTAssertEqual(pending, 0)
            } else {
                config.value = try OfflineQueueSettings(maxEntries: 1)
                let reserved = await q.reserve(body: eventBody("N"), generation: q.generationToken())
                XCTAssertNotNil(reserved)
                XCTAssertEqual(try storedNames(), ["N"])
            }
            let pruned = await q.configurationEvidenceForTests()
            XCTAssertTrue(pruned.marks.isEmpty, "refusal marks cannot outlive expired or overflowing entries")
            await q.stop()
        }
    }

    func testBackgroundPassProbesOneUnmarkedEntry() async throws {
        try seed(["A", "B", "C"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["A": [403, 403]])
        let q = queue(sender)
        await q.start(foreground: false)
        clocks.advance(60)
        await q.start(foreground: false)
        let sent = await sender.sent
        XCTAssertEqual(sent, ["A", "B"])
        await assertState(q, pending: 2)
        let timer = await q.hasRetryTimerForTests
        XCTAssertFalse(timer)
    }

    func testConvictionUsesRejectedDeleteFailurePath() async throws {
        for status in [400, 403] {
            try seed(["A"])
            let fault = ProbeWriteFault()
            let sender = ConfigurationProbeSender(clocks, statuses: ["A": [403, status]])
            let q = queue(sender, write: { try fault.write($0, to: $1) })
            await q.flush()
            clocks.advance(0.000_1)
            _ = await q.submit(body: eventBody("B"), generation: q.generationToken())
            fault.fails = true
            await q.flush()
            let sent = await sender.sent
            XCTAssertEqual(sent, ["A", "B", "A"])
            await assertState(q, pending: 0)
            XCTAssertEqual(try storedNames(), ["A"], "the refused delete remains on disk")
            XCTAssertTrue(sink.reports.contains(.storageFailure(.delete, type: "CocoaError")))
            XCTAssertTrue(drops.contains(.dropped(.rejected, count: 1, status: status, errors: ["HTTP \(status)"])))
            await q.flush()
            let again = await sender.sent
            XCTAssertEqual(again, sent, "a rejected entry is not resent when its delete fails")
            fault.fails = false
            await q.flush()
            XCTAssertEqual(try storedNames(), [])
            await q.stop()
        }
    }

    func testConfigurationChangeResetsMarksAndEvidence() async throws {
        for status in [403, 500] {
            try seed(["A"])
            let sender = ConfigurationProbeSender(clocks, statuses: ["A": [status, status, status]])
            let q = queue(sender)
            await q.flush()
            clocks.advance(0.000_1)
            _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
            if status == 500 { await q.flush() }
            let before = await q.configurationEvidenceForTests()
            XCTAssertEqual(before.marks.count, 1)
            XCTAssertNotNil(before.deliveredAt)
            q.markConfigurationChange() // key/section or proxyUrl was changed by the registry
            await q.configurationMarked()
            let reset = await q.configurationEvidenceForTests()
            XCTAssertTrue(reset.marks.isEmpty)
            XCTAssertNil(reset.deliveredAt)
            await q.flush()
            await assertState(q, pending: 1, pause: status == 403 ? .configuration : .server,
                              remaining: status == 403 ? 60 : 5)
            let after = await q.configurationEvidenceForTests()
            XCTAssertEqual(after.marks.values.first?.personalStep, 0)
            XCTAssertNil(after.marks.values.first?.retryAt)
            await q.stop()
        }
    }

    func testClearQueueResetsMarksAndEvidence() async throws {
        for status in [403, 500] {
            try seed(["A"])
            let sender = ConfigurationProbeSender(clocks, statuses: ["A": [status, status], "new": [403]])
            let q = queue(sender)
            await q.flush()
            clocks.advance(0.000_1)
            _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
            if status == 500 { await q.flush() }
            try await q.clear()
            let reset = await q.configurationEvidenceForTests()
            XCTAssertTrue(reset.marks.isEmpty)
            XCTAssertNil(reset.deliveredAt)
            clocks.advance(0.000_1)
            _ = await q.submit(body: eventBody("new"), generation: q.generationToken())
            await assertState(q, pending: 1, pause: .configuration, remaining: 60)
            XCTAssertEqual(drops, [])
            await q.stop()
        }
    }

    func testStaleGenerationAnswerSetsNoMark() async throws {
        for status in [200, 403, 500, 600] {
            try seed(["A"])
            let gate = ProbeFlightGate()
            let q = makeQueue { await gate.send($0) }
            let pass = Task { await q.flush() }
            await eventually { await gate.waiting }
            q.markConfigurationChange()
            await gate.release(.status(status))
            await pass.value
            let reset = await q.configurationEvidenceForTests()
            XCTAssertTrue(reset.marks.isEmpty)
            XCTAssertNil(reset.deliveredAt, "the old setup's 2xx is not evidence for this one")
            let counted = status == 500 || status == 600
            await assertState(q, pending: status == 200 ? 0 : 1, pause: counted ? .server : nil,
                              remaining: counted ? 5 : 0)
            let stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
            XCTAssertEqual(stored.map(\.attempts), status == 200 ? [] : [counted ? 1 : 0])
            if status == 600 { XCTAssertTrue(sink.reports.contains(.localFailure(type: "HTTP 600"))) }
            await q.stop()
        }
    }

    func testStaleOnlineServerAndLocalFailuresKeepBaseAccountingAndReports() async throws {
        for local in [false, true] {
            try seed([])
            let gate = ProbeFlightGate()
            let q = makeQueue { entry in
                _ = await gate.send(entry)
                if local { throw NetworkError.invalidResponse }
                return .status(500)
            }
            let submit = Task { await q.submit(body: eventBody("X"), generation: q.generationToken()) }
            await eventually { await gate.waiting }
            q.markConfigurationChange()
            await gate.release(.ok())
            let result = await submit.value
            XCTAssertNil(result)
            await assertState(q, pending: 1, pause: .server, remaining: 5)
            let stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
            XCTAssertEqual(stored.map(\.attempts), [1])
            let state = await q.configurationEvidenceForTests()
            XCTAssertTrue(state.marks.isEmpty)
            XCTAssertNil(state.deliveredAt)
            let report: QueueReport = local ? .localFailure(type: "NetworkError.invalidResponse")
                : .serverIncident(status: 500, retryAfter: nil)
            XCTAssertTrue(sink.reports.contains(report))
            await q.stop()
        }
    }

    func testClearDuringProbeFlightLeavesNoMark() async throws {
        try seed(["A", "B"])
        let gate = ProbeFlightGate()
        let q = makeQueue { entry in
            if probeName(entry) == "A" { return .status(403) }
            return await gate.send(entry)
        }
        await q.start()
        clocks.advance(60)
        let pass = Task { await q.start() }
        await eventually { await gate.waiting }
        try await q.clear()
        await gate.release(.ok())
        await pass.value
        await assertState(q, pending: 0)
        let reset = await q.configurationEvidenceForTests()
        XCTAssertTrue(reset.marks.isEmpty)
        XCTAssertNil(reset.deliveredAt, "the cleared probe's answer is ignored")
    }

    func testFlushIgnoresPersonalTimersButKeepsRetryAfter() async throws {
        try seed(["X"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["X": Array(repeating: 500, count: 8)])
        let q = queue(sender)
        await q.flush()
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        await q.flush()
        for _ in 0..<6 {
            let evidence = await q.configurationEvidenceForTests()
            let deadline = try XCTUnwrap(evidence.marks.values.first?.retryAt)
            clocks.advance(deadline - clocks.mono)
            clocks.advance(0.000_1)
            _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
            await q.start()
        }
        let evidence = await q.configurationEvidenceForTests()
        XCTAssertEqual(evidence.marks.values.first?.retryAt, clocks.mono + 1800)
        let reservation = await q.reserve(body: eventBody("retry-after"), generation: q.generationToken())
        _ = await q.sendReserved(try XCTUnwrap(reservation), body: eventBody("retry-after"),
                                sender: { _ in .status(503, retryAfter: "120") })
        let count = await sender.sent.count
        await q.flush()
        let blocked = await sender.sent.count
        XCTAssertEqual(blocked, count, "Retry-After still blocks a forced pass")
        clocks.advance(120)
        await q.flush()
        await assertState(q, pending: 0)
        let sent = await sender.sent
        XCTAssertEqual(sent.suffix(2), ["retry-after", "X"], "flush keeps unmarked-first order")
    }

    func testRestartForgetsMarksAndPersonalTimersButKeepsAttempts() async throws {
        try seed(["X"])
        let sender = ConfigurationProbeSender(clocks, statuses: ["X": [500, 500, 500]])
        let first = queue(sender)
        await first.flush()
        clocks.advance(0.000_1)
        _ = await first.submit(body: eventBody("N"), generation: first.generationToken())
        await first.flush()
        let stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
        XCTAssertEqual(stored.map(\.attempts), [2])
        await first.stop()
        let restarted = queue(sender)
        let fresh = await restarted.configurationEvidenceForTests()
        XCTAssertTrue(fresh.marks.isEmpty)
        XCTAssertNil(fresh.deliveredAt)
        await restarted.start()
        await assertState(restarted, pending: 1, pause: .server, remaining: 5)
        let after = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
        XCTAssertEqual(after.map(\.attempts), [3])
        XCTAssertEqual(after.first?.firstServerFailureAt, stored.first?.firstServerFailureAt)
    }

    func testLonePoisonWakesAtItsPersonalDeadline() async throws {
        try seed(["X"])
        let timer = ProbeTimerGate()
        let sender = ConfigurationProbeSender(clocks, statuses: ["X": Array(repeating: 500, count: 6)])
        let q = makeQueue(retrySleep: { try await timer.sleep($0) }) { await sender.send($0) }
        await q.flush()
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        await q.start()
        await eventually { !timer.activeDelays.isEmpty }
        XCTAssertEqual(timer.activeDelays, [5_000_000_000])
        clocks.advance(5)
        timer.fireNext()
        await eventually { await sender.sent.count == 4 }
        await eventually { await q.isIdleForTests() && !timer.activeDelays.isEmpty }
        XCTAssertEqual(timer.activeDelays, [15_000_000_000], "the second personal step is not the 5 s fallback")
        clocks.advance(15)
        timer.fireNext()
        await eventually { await sender.sent.count == 5 }
        await eventually { await q.isIdleForTests() && !timer.activeDelays.isEmpty }
        XCTAssertEqual(timer.activeDelays, [45_000_000_000])
        await assertState(q, pending: 1)
    }

    func testPersonalTimersPauseInBackgroundAndResetWithConfigurationAndClear() async throws {
        try seed(["X"])
        let timer = ProbeTimerGate()
        let sender = ConfigurationProbeSender(clocks, statuses: ["X": Array(repeating: 500, count: 8)])
        let q = makeQueue(retrySleep: { try await timer.sleep($0) }) { await sender.send($0) }
        await q.start(foreground: false)
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        await eventually { await q.isIdleForTests() }
        XCTAssertTrue(timer.activeDelays.isEmpty)
        clocks.advance(5)
        await q.start(foreground: false)
        let sent = await sender.sent
        XCTAssertEqual(sent, ["X", "N", "X", "X"], "a background wake sends only one eligible entry")
        XCTAssertTrue(timer.activeDelays.isEmpty)
        await q.setForeground(true)
        await eventually { !timer.activeDelays.isEmpty }
        XCTAssertEqual(timer.activeDelays, [15_000_000_000])
        await q.setForeground(false)
        await eventually { timer.activeDelays.isEmpty }
        clocks.advance(15)
        await q.start(foreground: false)
        await q.setForeground(true)
        await eventually { !timer.activeDelays.isEmpty }
        XCTAssertEqual(timer.activeDelays, [45_000_000_000])
        await q.configurationChanged()
        await eventually { timer.activeDelays == [5_000_000_000] }
        let reset = await q.configurationEvidenceForTests()
        XCTAssertEqual(reset.marks.values.first?.personalStep, 0)
        try await q.clear()
        await eventually { timer.activeDelays.isEmpty }
        let hasTimer = await q.hasRetryTimerForTests
        XCTAssertFalse(hasTimer)
    }

    func testUnmarkedFailurePausesQueueAndSupersedesPersonalTimer() async throws {
        try seed(["X"])
        let timer = ProbeTimerGate()
        let sender = ConfigurationProbeSender(clocks, statuses: ["X": [500, 500, 500], "Y": [403]])
        let q = makeQueue(retrySleep: { try await timer.sleep($0) }) { await sender.send($0) }
        await q.flush()
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        await q.start()
        await eventually { timer.activeDelays == [5_000_000_000] }
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("Y"), generation: q.generationToken())
        await assertState(q, pending: 2, pause: .configuration, remaining: 60)
        await eventually { timer.activeDelays == [60_000_000_000] }
        clocks.advance(5)
        await q.start()
        let waiting = await sender.sent
        XCTAssertEqual(waiting, ["X", "N", "X", "Y"], "a due personal timer cannot bypass the queue pause")
        clocks.advance(55)
        timer.fireNext()
        await eventually { await sender.sent.count == 6 }
        await eventually { await q.isIdleForTests() }
        await assertState(q, pending: 1)
        let sent = await sender.sent
        XCTAssertEqual(sent, ["X", "N", "X", "Y", "X", "Y"])
        XCTAssertEqual(drops, [], "a marked entry never prevents the next unmarked failure from pausing")
    }

    func testPersonalTimerUsesEarliestEntryDeadline() async throws {
        try seed(["A", "B", "C", "D", "E"])
        let timer = ProbeTimerGate()
        let sender = ConfigurationProbeSender(clocks, statuses: ["A": [500, 500], "D": [500, 500]])
        let q = makeQueue(retrySleep: { try await timer.sleep($0) }) { await sender.send($0) }
        await q.start()
        clocks.advance(5)
        await q.start()
        clocks.advance(5)
        await q.start()
        await eventually { !timer.activeDelays.isEmpty }
        XCTAssertEqual(timer.activeDelays, [4_000_000_000], "A's deadline is one second before D's")
        await assertState(q, pending: 2)
    }

    func testPersonalFailureUsesThePersistedRetryBudgetAndDropSummary() async throws {
        let entry = OfflineEventQueue.Entry(id: UUID(), createdAt: clocks.wall, body: eventBody("X"),
            attempts: 6, firstServerFailureAt: clocks.wall.addingTimeInterval(-25 * 3600))
        try JSONEncoder().encode([entry]).write(to: file)
        let timer = ProbeTimerGate()
        let sender = ConfigurationProbeSender(clocks, statuses: ["X": [500, 500, 500, 500]])
        let q = makeQueue(retrySleep: { try await timer.sleep($0) }) { await sender.send($0) }
        await q.flush()
        clocks.advance(0.000_1)
        _ = await q.submit(body: eventBody("N"), generation: q.generationToken())
        await q.start()
        await eventually { !timer.activeDelays.isEmpty }
        clocks.advance(5)
        timer.fireNext()
        await eventually { await sender.sent.count == 4 }
        await eventually { await q.isIdleForTests() && !timer.activeDelays.isEmpty }
        XCTAssertEqual(timer.activeDelays, [15_000_000_000])
        clocks.advance(15)
        timer.fireNext()
        await eventually { await sender.sent.count == 5 }
        await eventually { await q.isIdleForTests() }
        await assertState(q, pending: 0)
        XCTAssertEqual(drops, [.dropped(.retryBudget, count: 1, errors: ["HTTP 500"])])
        XCTAssertEqual(try storedNames(), [])
        let evidence = await q.configurationEvidenceForTests()
        XCTAssertTrue(evidence.marks.isEmpty)
    }
}

private func probeName(_ entry: OfflineEventQueue.Entry) -> String {
    let json = (try? JSONSerialization.jsonObject(with: entry.body)) as? [String: Any]
    return (json?["data"] as? [[String: Any]])?.first?["name"] as? String ?? "large"
}

private actor ConfigurationProbeSender {
    private let clocks: TestClocks
    private var statuses: [String: [Int]]
    private var fallback = 200
    private(set) var sent: [String] = []
    private(set) var delivered: [String] = []

    init(_ clocks: TestClocks, statuses: [String: [Int]]) {
        self.clocks = clocks
        self.statuses = statuses
    }
    func setFallback(_ status: Int) { fallback = status }
    func send(_ entry: OfflineEventQueue.Entry) -> EventDeliveryResponse {
        let name = probeName(entry)
        sent.append(name)
        clocks.advance(1)
        let status = statuses[name]?.isEmpty == false ? statuses[name]!.removeFirst() : fallback
        if (200...299).contains(status) { delivered.append(name) }
        return .status(status)
    }
}

private final class ProbeWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var fails: Bool {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); defer { lock.unlock() }; value = newValue }
    }
    func write(_ data: Data, to url: URL) throws {
        if fails { throw CocoaError(.fileWriteOutOfSpace) }
        try data.write(to: url, options: .atomic)
    }
}

private actor ProbeFlightGate {
    private var continuation: CheckedContinuation<EventDeliveryResponse, Never>?
    var waiting: Bool { continuation != nil }
    func send(_ entry: OfflineEventQueue.Entry) async -> EventDeliveryResponse {
        await withCheckedContinuation { continuation = $0 }
    }
    func release(_ response: EventDeliveryResponse) {
        continuation?.resume(returning: response)
        continuation = nil
    }
}

/// A cancellable queue timer driven by the fake clock and an explicit fire, without real waits.
private final class ProbeTimerGate: @unchecked Sendable {
    private struct Wait {
        let id: UUID
        let nanos: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }
    private let lock = NSLock()
    private var pending: [Wait] = []
    private var cancelled: Set<UUID> = []
    var activeDelays: [UInt64] {
        lock.lock(); defer { lock.unlock() }
        return pending.map(\.nanos)
    }
    func sleep(_ nanos: UInt64) async throws {
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                let cancelled = self.cancelled.remove(id) != nil
                if !cancelled { pending.append(Wait(id: id, nanos: nanos, continuation: continuation)) }
                lock.unlock()
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        }, onCancel: { self.cancel(id) })
    }
    private func cancel(_ id: UUID) {
        lock.lock()
        let wait: Wait?
        if let index = pending.firstIndex(where: { $0.id == id }) { wait = pending.remove(at: index) }
        else { cancelled.insert(id); wait = nil }
        lock.unlock()
        wait?.continuation.resume(throwing: CancellationError())
    }
    func fireNext() {
        lock.lock()
        let wait = pending.isEmpty ? nil : pending.removeFirst()
        lock.unlock()
        wait?.continuation.resume()
    }
}
