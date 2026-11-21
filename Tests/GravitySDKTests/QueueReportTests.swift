import XCTest
@testable import GravitySDK

/// Queue reports (Sentry rules 4–5): no report per failed attempt, drops go out as one summary
/// per reason, and every report has a fixed `[EventQueue]` type without bodies or queries.
final class QueueReportTests: XCTestCase {
    private var root: URL!
    private var file: URL { root.appendingPathComponent("events.json") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        ReportOnceFlag.configuration.resetForTests()
    }

    override func tearDownWithError() throws {
        ReportOnceFlag.configuration.resetForTests()
        try? FileManager.default.removeItem(at: root)
    }

    private func writeEntries(_ entries: [OfflineEventQueue.Entry]) throws {
        try JSONEncoder().encode(entries).write(to: file)
    }

    private func entries(_ count: Int, createdAt: Date) -> [OfflineEventQueue.Entry] {
        (0..<count).map { OfflineEventQueue.Entry(id: UUID(), createdAt: createdAt, body: eventBody("e\($0)")) }
    }

    // MARK: - Queue behaviour

    func testQueuedFailuresAreNotReportedPerEvent() async throws {
        let clocks = TestClocks()
        try writeEntries(entries(3, createdAt: clocks.wall))
        let sink = QueueReportSink()
        let sender = ScriptedSender(fallback: .success(.status(503)))
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall }, report: sink.add,
                                      monitorFactory: { nil }, send: { try await sender.send($0) })
        for _ in 0..<3 { await queue.flush() }
        let sends = await sender.count
        XCTAssertEqual(sends, 3)
        XCTAssertEqual(sink.reports, [])
        await queue.stop()
    }

    func testExpiredAndOverflowAreOneSummaryEach() async throws {
        let clocks = TestClocks()
        try writeEntries(entries(3, createdAt: clocks.wall.addingTimeInterval(-8 * 24 * 3600))
                         + entries(4, createdAt: clocks.wall))
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, settings: { try! OfflineQueueSettings(maxEntries: 2) },
                                      now: { clocks.wall }, report: sink.add, monitorFactory: { nil },
                                      send: { _ in .ok() })
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 2)
        _ = await queue.pendingCount()
        XCTAssertEqual(sink.reports, [.dropped(.expired, count: 3), .dropped(.overflow, count: 2)])
        await queue.stop()
    }

    func testReserveOverflowIsOneSummary() async throws {
        let clocks = TestClocks()
        try writeEntries(entries(3, createdAt: clocks.wall))
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, settings: { try! OfflineQueueSettings(maxEntries: 3) },
                                      now: { clocks.wall }, report: sink.add, monitorFactory: { nil },
                                      send: { _ in .ok() })
        let reservation = await queue.reserve(body: eventBody("new"), generation: queue.generationToken())
        XCTAssertNotNil(reservation)
        XCTAssertEqual(sink.reports, [.dropped(.overflow, count: 1)])
        await queue.stop()
    }

    func testPruneAndReserveOverflowIsOneSummary() async throws {
        let clocks = TestClocks()
        try writeEntries(entries(3, createdAt: clocks.wall))
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, settings: { try! OfflineQueueSettings(maxEntries: 2) },
                                      now: { clocks.wall }, report: sink.add, monitorFactory: { nil },
                                      send: { _ in .ok() })
        let reservation = await queue.reserve(body: eventBody("new"), generation: queue.generationToken())
        XCTAssertNotNil(reservation)
        XCTAssertEqual(sink.reports, [.dropped(.overflow, count: 2)], "one reserve, one overflow summary")
        await queue.stop()
    }

    func testPruneWriteFailureIsADelete() async throws {
        let clocks = TestClocks()
        try writeEntries(entries(1, createdAt: clocks.wall.addingTimeInterval(-8 * 24 * 3600)) + entries(1, createdAt: clocks.wall))
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall }, report: sink.add, monitorFactory: { nil },
                                      write: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }, send: { _ in .ok() })
        _ = await queue.pendingCount()
        XCTAssertEqual(sink.reports, [.storageFailure(.delete, type: "CocoaError")],
                       "removing expired entries is a delete; nothing is reported dropped before it is written")
        await queue.stop()
    }

    func testRejectedDropsSummarizedPerStatusInPass() async throws {
        let clocks = TestClocks()
        try writeEntries(entries(3, createdAt: clocks.wall))
        let sink = QueueReportSink()
        let sender = ScriptedSender([.success(.status(400, body: "SECRET_BODY")), .success(.status(400)),
                                     .success(.status(422))])
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall }, report: sink.add,
                                      monitorFactory: { nil }, send: { try await sender.send($0) })
        await queue.flush()
        XCTAssertEqual(sink.reports, [.dropped(.rejected, count: 2, status: 400, errors: ["HTTP 400"]),
                                      .dropped(.rejected, count: 1, status: 422, errors: ["HTTP 422"])])
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        await queue.stop()
    }

    func testEachPassHasItsOwnSummary() async throws {
        let clocks = TestClocks()
        try writeEntries(entries(1, createdAt: clocks.wall))
        let sink = QueueReportSink()
        let sender = ScriptedSender(fallback: .success(.status(400)))
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall }, report: sink.add,
                                      monitorFactory: { nil }, send: { try await sender.send($0) })
        await queue.flush()
        try writeEntries(entries(1, createdAt: clocks.wall))
        let reloaded = OfflineEventQueue(fileURL: file, now: { clocks.wall }, report: sink.add,
                                         monitorFactory: { nil }, send: { try await sender.send($0) })
        await reloaded.flush()
        let drop = QueueReport.dropped(.rejected, count: 1, status: 400, errors: ["HTTP 400"])
        XCTAssertEqual(sink.reports, [drop, drop], "a summary belongs to the pass that made it")
        await queue.stop()
        await reloaded.stop()
    }

    func testSummaryIsSentOnceWhenThePassIsCancelled() async throws {
        let clocks = TestClocks()
        try writeEntries(entries(2, createdAt: clocks.wall))
        let sink = QueueReportSink()
        let started = expectation(description: "second send started")
        let calls = TestRequestRecorder<Int>()
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall }, report: sink.add,
                                      monitorFactory: { nil }, send: { _ in
            calls.append(1)
            if calls.values.count == 1 { return .status(400) }
            started.fulfill()
            try await Task.sleep(nanoseconds: 30_000_000_000)
            return .ok()
        })
        let flush = Task { await queue.flush() }
        await fulfillment(of: [started], timeout: 5)
        await queue.stop()
        await flush.value
        XCTAssertEqual(sink.reports, [.dropped(.rejected, count: 1, status: 400, errors: ["HTTP 400"])])
    }

    func testRetryBudgetDropIsOneSummaryPerPass() async throws {
        let clocks = TestClocks()
        let exhausted = (0..<3).map { index -> OfflineEventQueue.Entry in
            var entry = OfflineEventQueue.Entry(id: UUID(), createdAt: clocks.wall, body: eventBody("b\(index)"))
            entry.attempts = 9
            entry.firstServerFailureAt = clocks.wall.addingTimeInterval(-25 * 3600)
            return entry
        }
        try writeEntries(exhausted)
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall }, report: sink.add,
                                      monitorFactory: { nil }, send: { _ in .status(503) })
        await queue.flush()
        XCTAssertEqual(sink.reports, [.dropped(.retryBudget, count: 3, errors: ["HTTP 503"])])
        await queue.stop()
    }

    /// No "queued" report: an online server failure is only the incident's one warning.
    func testOnlineFailureHasNoQueuedReport() async throws {
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, report: sink.add, monitorFactory: { nil },
                                      send: { _ in .status(503) })
        let response = await queue.submit(body: eventBody(), generation: queue.generationToken())
        XCTAssertNil(response)
        XCTAssertEqual(sink.reports, [.serverIncident(status: 503, retryAfter: nil)])
        XCTAssertFalse(sink.reports.contains { $0.diagnostic.message.contains("queued") })
        await queue.stop()
    }

    /// An online 4xx sent without the queue (queue off, body over 64 KB) dropped nothing from
    /// a queue: it is reported as a rejected event, not as a queue drop summary.
    func testOnlineRejectedEventWithoutTheQueueIsNotADropSummary() async throws {
        let sink = QueueReportSink()
        let off = OfflineQueueSettings.self
        let disabled = OfflineEventQueue(fileURL: file, settings: { try! off.init(enabled: false) }, report: sink.add,
                                         monitorFactory: { nil }, send: { _ in .status(400) })
        _ = await disabled.submit(body: eventBody(), generation: disabled.generationToken())
        XCTAssertEqual(sink.reports, [.rejectedOutsideQueue(status: 400, error: "HTTP 400")])
        await disabled.stop()

        let large = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, report: large.add, monitorFactory: { nil },
                                      send: { _ in .status(422) })
        let padding = String(repeating: "x", count: OfflineEventQueue.maxPersistedBodyBytes)
        _ = await queue.submit(body: eventBody(padding), generation: queue.generationToken())
        XCTAssertEqual(large.reports, [.bodyTooLarge, .rejectedOutsideQueue(status: 422, error: "HTTP 422")])
        XCTAssertFalse(large.reports.contains { $0.diagnostic.text.contains("dropped") })
        await queue.stop()
    }

    func testOnlineRejectedEntryIsReportedAtOnce() async throws {
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, report: sink.add, monitorFactory: { nil },
                                      send: { _ in .status(409) })
        _ = await queue.submit(body: eventBody(), generation: queue.generationToken())
        XCTAssertEqual(sink.reports, [.dropped(.rejected, count: 1, status: 409, errors: ["HTTP 409"])])
        await queue.stop()
    }

    func testNetworkFailureIsSilentAndTlsFailureBecomesTlsWarning() async throws {
        let sink = QueueReportSink()
        let sender = ScriptedSender([
            .failure(NetworkError.transportError(code: URLError.Code.cannotConnectToHost.rawValue, method: "POST",
                                                 url: "https://h/v2/event?token=SECRET")),
            .failure(URLError(.notConnectedToInternet)),
        ], fallback: .failure(NetworkError.transportError(code: URLError.Code.serverCertificateUntrusted.rawValue,
                                                          method: "POST", url: "https://h/v2/event")))
        let queue = OfflineEventQueue(fileURL: file, report: sink.add, monitorFactory: { nil },
                                      send: { try await sender.send($0) })
        _ = await queue.submit(body: eventBody(), generation: queue.generationToken())
        await queue.flush()
        XCTAssertEqual(sink.reports, [], "network failures are not reported")
        await queue.flush()
        XCTAssertEqual(sink.reports, [.tls])
        await queue.stop()
    }

    func testLocalFailureIsReportedByTypeOnly() async throws {
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, report: sink.add, monitorFactory: { nil },
                                      send: { _ in throw NetworkError.invalidResponse })
        _ = await queue.submit(body: eventBody(), generation: queue.generationToken())
        XCTAssertEqual(sink.reports, [.localFailure(type: "NetworkError.invalidResponse")])
        await queue.stop()
    }

    func testUnqueuedOnlineFailuresFollowTheReportTable() async throws {
        let sink = QueueReportSink()
        let sender = ScriptedSender([
            .success(.status(503)), .success(.status(429, retryAfter: "30")), .success(.status(400)),
            .success(.status(401)), .success(.status(403)), .failure(URLError(.timedOut)),
            .failure(NetworkError.invalidURL("ftp://SECRET")),
        ])
        let queue = OfflineEventQueue(fileURL: file, settings: { try! OfflineQueueSettings(enabled: false) },
                                      report: sink.add, monitorFactory: { nil }, send: { try await sender.send($0) })
        for _ in 0..<7 { _ = await queue.submit(body: eventBody(), generation: queue.generationToken()) }
        XCTAssertEqual(sink.reports, [
            .serverIncident(status: 503, retryAfter: nil),
            .serverIncident(status: 429, retryAfter: 30),
            .rejectedOutsideQueue(status: 400, error: "HTTP 400"),
            .configurationRefused(status: 401),
            .localFailure(type: "NetworkError.invalidURL"),
        ], "configuration is refused once per launch and a network failure is silent")
        await queue.stop()
    }

    func testStorageWriteFailureIsReportedOnceAndNetworkFailureIsNot() async throws {
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, report: sink.add, monitorFactory: { nil },
                                      write: { _, _ in throw CocoaError(.fileWriteOutOfSpace) },
                                      send: { _ in throw URLError(.notConnectedToInternet) })
        for _ in 0..<3 { _ = await queue.submit(body: eventBody(), generation: queue.generationToken()) }
        XCTAssertEqual(sink.reports, [.storageFailure(.write, type: "CocoaError")])
        await queue.stop()
    }

    func testDeleteFailureIsReportedAsDelete() async throws {
        let clocks = TestClocks()
        try writeEntries(entries(1, createdAt: clocks.wall))
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, now: { clocks.wall }, report: sink.add, monitorFactory: { nil },
                                      write: { _, _ in throw CocoaError(.fileWriteNoPermission) },
                                      send: { _ in .ok() })
        await queue.flush()
        XCTAssertEqual(sink.reports, [.storageFailure(.delete, type: "CocoaError")])
        await queue.stop()
    }

    func testCorruptFileIsOneUnreadableReportWithoutItsBytes() async throws {
        try Data("corrupt bytes SECRET".utf8).write(to: file)
        let sink = QueueReportSink()
        let queue = OfflineEventQueue(fileURL: file, report: sink.add, monitorFactory: { nil }, send: { _ in .ok() })
        _ = await queue.pendingCount()
        _ = await queue.pendingCount()
        XCTAssertEqual(sink.reports, [.unreadable(lost: 1, futureVersion: 0)])
        await queue.stop()
    }

    // MARK: - DropSummary and descriptions

    func testDropSummaryGroupsInOrderAndBoundsDescriptions() {
        var summary = DropSummary()
        summary.add(.rejected, status: 400, error: "HTTP 400")
        summary.add(.retryBudget, error: "HTTP 503")
        summary.add(.rejected, status: 400, error: "HTTP 400")
        summary.add(.rejected, status: 422)
        summary.add(.expired, count: 0)
        for index in 0..<8 { summary.add(.retryBudget, error: "E\(index)") }
        summary.add(.retryBudget, error: String(repeating: "x", count: 500) + " https://u:SECRET@h.test/p?token=SECRET")
        let reports = summary.take()
        XCTAssertEqual(reports.count, 3)
        XCTAssertEqual(reports[0], .dropped(.rejected, count: 2, status: 400, errors: ["HTTP 400"]))
        XCTAssertEqual(reports[1], .dropped(.retryBudget, count: 10, errors: ["HTTP 503", "E0", "E1", "E2", "E3"]))
        XCTAssertEqual(reports[2], .dropped(.rejected, count: 1, status: 422))
        XCTAssertEqual(summary.take(), [], "take empties the summary")

        var long = DropSummary()
        long.add(.retryBudget, error: "https://u:SECRET@h.test/p?token=SECRET " + String(repeating: "y", count: 500))
        guard case .dropped(_, _, _, let errors) = long.take().first else { return XCTFail("no summary") }
        XCTAssertEqual(errors.count, 1)
        XCTAssertLessThanOrEqual(errors[0].count, 200)
        XCTAssertFalse(errors[0].contains("SECRET"))
    }

    func testFailureDescriptionHasStatusOrTypeOnly() {
        XCTAssertEqual(failureDescription(response: .status(503, body: "SECRET"), error: nil), "HTTP 503")
        XCTAssertEqual(failureDescription(response: nil, error: NetworkError.invalidResponse), "NetworkError.invalidResponse")
        XCTAssertEqual(failureDescription(response: nil, error: NetworkError.invalidURL("https://SECRET")), "NetworkError.invalidURL")
        XCTAssertEqual(failureDescription(response: nil, error: NetworkError.transportError(code: -1, method: "POST", url: "x?SECRET")),
                       "NetworkError.transportError")
        XCTAssertEqual(failureDescription(response: nil, error: NetworkError.httpError(statusCode: 500)), "NetworkError.httpError")
        XCTAssertEqual(failureDescription(response: nil, error: CocoaError(.fileWriteOutOfSpace)), "CocoaError")
        XCTAssertEqual(failureDescription(response: nil, error: URLError(.badURL)), "URLError")
        XCTAssertEqual(failureDescription(response: nil, error: NSError(domain: NSCocoaErrorDomain, code: 257)), "CocoaError")
        XCTAssertEqual(failureDescription(response: nil, error: NSError(domain: NSPOSIXErrorDomain, code: 28)), "POSIXError")
        let decoding = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "SECRET"))
        XCTAssertEqual(failureDescription(response: nil, error: decoding), "DecodingError")
        XCTAssertEqual(failureDescription(response: .status(200), error: NetworkError.invalidResponse), "NetworkError.invalidResponse")
    }

    func testReportOnceFlagClaimsOnce() {
        let flag = ReportOnceFlag()
        XCTAssertTrue(flag.claim())
        XCTAssertFalse(flag.claim())
        flag.resetForTests()
        XCTAssertTrue(flag.claim())
    }

    // MARK: - Wire

    func testReportWireCarriesNoBodyOrQuery() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: "https://user:SECRET@proxy.test/v2")
        defer { sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil) }
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let repository = GravityRepository(urlSession: URLSession(configuration: .ephemeral),
                                           errorEndpoint: URL(string: server.url + "/error")!)
        let task = repository.reportEventQueue(.dropped(.rejected, count: 2, status: 400, errors: ["HTTP 400"]))
        XCTAssertNotNil(task)
        await task?.value
        let requests = await server.waitFor(1)
        let body = try XCTUnwrap(requests.first?.body)
        XCTAssertEqual(body["message"] as? String, "[EventQueue] Event queue dropped entries: HTTP 400")
        XCTAssertEqual(body["level"] as? String, "warning")
        XCTAssertEqual(body["stacktrace"] as? String, "")
        let extra = try XCTUnwrap(body["extra"] as? [String: String])
        XCTAssertEqual(extra, ["count": "2", "error": "HTTP 400", "errors": "HTTP 400"])
        let raw = String(decoding: try XCTUnwrap(requests.first?.rawBody), as: UTF8.self)
        XCTAssertFalse(raw.contains("SECRET"))
        XCTAssertFalse(raw.contains("proxy.test"), "no proxy address in a queue report")
    }

    func testEveryReportHasItsMessageLevelAndExtra() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: "https://proxy.test/v2")
        defer { sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil) }
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let repository = GravityRepository(urlSession: URLSession(configuration: .ephemeral),
                                           errorReportLimiter: ErrorReportLimiter(limit: 50),
                                           errorEndpoint: URL(string: server.url + "/error")!)
        let cases: [(QueueReport, String, String, [String: String])] = [
            (.dropped(.expired, count: 3), "[EventQueue] Event queue dropped entries: expired", "warning", ["count": "3"]),
            (.dropped(.retryBudget, count: 2, errors: ["HTTP 503", "URLError"]),
             "[EventQueue] Event queue dropped entries: retry budget", "warning",
             ["count": "2", "error": "HTTP 503", "errors": "HTTP 503; URLError"]),
            (.serverIncident(status: 503, retryAfter: 30), "[EventQueue] Event delivery failed: HTTP 503 (Retry-After)",
             "warning", ["retryAfterMs": "30000"]),
            (.serverIncident(status: nil, retryAfter: nil), "[EventQueue] Event delivery failed", "warning",
             [:]),
            (.configurationPause(status: 401), "[EventQueue] Event queue paused: HTTP 401", "error", [:]),
            (.configurationRefused(status: 403), "[EventQueue] Event delivery refused by configuration: HTTP 403", "error",
             [:]),
            (.localFailure(type: "NetworkError.invalidResponse"),
             "[EventQueue] Event send failed locally: NetworkError.invalidResponse", "error", [:]),
            (.storageFailure(.write, type: "CocoaError"), "[EventQueue] Event queue storage unavailable: write CocoaError",
             "error", [:]),
            (.storageFailure(.delete, type: "URLError"), "[EventQueue] Event queue storage unavailable: delete URLError",
             "warning", [:]),
            (.unreadable(lost: 2, futureVersion: 1), "[EventQueue] Event queue entries unreadable", "error",
             ["lost": "2", "futureVersion": "1"]),
            (.unreadableResponse(length: 6, error: "DecodingError.dataCorrupted"), "[EventQueue] Event response unreadable",
             "warning", ["length": "6", "error": "DecodingError.dataCorrupted"]),
            (.bodyTooLarge, "[EventQueue] Event too large to persist", "warning", [:]),
            (.rejectedOutsideQueue(status: 400, error: "HTTP 400"), "[EventQueue] Event rejected: HTTP 400", "warning",
             ["error": "HTTP 400"]),
            (.tls, "[Network.tls] TLS handshake failed", "warning", [:]),
        ]
        for (index, item) in cases.enumerated() {
            let task = repository.reportEventQueue(item.0)
            await task?.value
            let requests = await server.waitFor(index + 1)
            let body = try XCTUnwrap(requests.last?.body)
            XCTAssertEqual(body["message"] as? String, item.1)
            XCTAssertEqual(body["level"] as? String, item.2, item.1)
            XCTAssertEqual(body["extra"] as? [String: String] ?? [:], item.3, item.1)
            XCTAssertEqual(body["stacktrace"] as? String, "", item.1)
        }
    }

    func testDefaultQueueReportsThroughTheRepository() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        GravityRepository.instance.resetErrorReportsForTests()
        let tag = UUID().uuidString
        let reported = expectation(description: "summary reached the repository")
        let observer = NotificationCenter.default.addObserver(forName: Notification.Name("GravityTestNetworkGuardBlocked"),
                                                              object: nil, queue: nil) { note in
            if (note.userInfo?["message"] as? String)?.contains("[EventQueue] Event queue dropped entries: HTTP 400") == true {
                reported.fulfill()
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        server.setResponseHandler { _ in .init(json: ["secret": "RESPONSE_SECRET \(tag)"], status: 400) }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        defer { sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil) }
        sdk.offlineEventQueue = EventQueueRegistry.makeQueue(fileURL: fixture.root.appendingPathComponent("default.json"),
                                                             apiKey: fixture.apiKey)
        sdk.setUser(userId: "report-owner", sessionId: "session")
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "drop", name: "drop")], pageContext: queueReportPage)
        await fulfillment(of: [reported], timeout: 3)
        await sdk.offlineEventQueue.stop()
    }
}

private let queueReportPage = PageContext(type: .other, data: [], location: "/queue")
