import XCTest
@testable import GravitySDK

/// The queue must let the repository decide whether a report type can be sent again.
/// All reports go to a loopback error endpoint, and every background send is awaited.
final class QueueReportRetryTests: XCTestCase {
    private var fixture: TemporarySDKFixture!
    private var sdk: GravitySDK!
    private var server: RecordingServer!
    private var repository: GravityRepository!
    private let clocks = TestClocks()
    private let reports = TestRequestRecorder<Task<Void, Never>>()
    private var queues: [OfflineEventQueue] = []
    private let page = PageContext(type: .other, data: [], location: "/report-retry")

    override func setUp() async throws {
        fixture = TemporarySDKFixture()
        sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        sdk.setUser(userId: "known", sessionId: "known-session")
        server = try RecordingServer()
        try await server.start()
        let clocks = clocks
        repository = GravityRepository(urlSession: URLSession(configuration: .ephemeral),
            errorReportLimiter: ErrorReportLimiter(now: { clocks.mono }),
            errorEndpoint: URL(string: server.url + "/error")!)
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: [:]) }
    }

    override func tearDown() async throws {
        for queue in queues { await queue.stop() }
        await settleReports()
        sdk?.setOptions(options: nil, contentSettings: nil, proxyUrl: nil)
        repository?.invalidateAndCancel()
        server?.stop()
        fixture = nil
    }

    private var messages: [String] {
        server.recorded.filter { $0.path == "/error" }.compactMap { $0.body["message"] as? String }
    }

    private func settleReports() async {
        for task in reports.values { await task.value }
    }

    private func report(_ value: QueueReport) {
        if let task = repository.reportEventQueue(value) { reports.append(task) }
    }

    private func failFirstReport() {
        let attempts = TestRequestRecorder<Void>()
        server.setResponseHandler { request in
            guard request.path == "/error" else { return .init(json: [:]) }
            attempts.append(())
            return .init(json: [:], status: attempts.values.count == 1 ? 503 : 200)
        }
    }

    private func queue(enabled: Bool = true, status: Int = 401, redirectWithoutStatus: Bool = false) -> OfflineEventQueue {
        let clocks = clocks
        let queue = OfflineEventQueue(fileURL: fixture.root.appendingPathComponent("queue-\(queues.count).json"),
            settings: { try! OfflineQueueSettings(enabled: enabled) }, now: { clocks.wall },
            jitter: { 0.5 }, report: { [weak self] in self?.report($0) }, clock: { clocks.mono },
            monitorFactory: { nil }, send: { _ in
                if redirectWithoutStatus { throw URLError(.httpTooManyRedirects) }
                return .status(status)
            })
        queues.append(queue)
        return queue
    }

    private func unreadableQueue() -> OfflineEventQueue {
        let queue = EventQueueRegistry.makeQueue(fileURL: fixture.root.appendingPathComponent("unreadable.json"),
            apiKey: fixture.apiKey, report: { [weak self] in self?.report($0) })
        queues.append(queue)
        sdk.offlineEventQueue = queue
        return queue
    }

    private func onlineUnreadableEvent() async throws {
        let result = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "t", name: "n")], pageContext: page)
        XCTAssertNil(result)
        await settleReports()
    }

    func testConfigurationPauseReportRetriesAfter503ThenStopsAfterDelivery() async throws {
        failFirstReport()
        let queue = queue()
        _ = await queue.submit(body: eventBody(), generation: queue.generationToken())
        await settleReports()
        XCTAssertEqual(messages, ["[EventQueue] Event delivery refused by configuration: HTTP 401"])
        await queue.flush()
        await settleReports()
        XCTAssertEqual(messages.count, 2, "a second 401 pause retries the undelivered report")
        await queue.flush()
        await settleReports()
        XCTAssertEqual(messages.count, 2, "a delivered type stays taken for the launch")
    }

    func testStorageFailureReportsAgainAfterSentryFailure() async throws {
        failFirstReport()
        let clocks = clocks
        let queue = OfflineEventQueue(fileURL: fixture.root.appendingPathComponent("storage.json"),
            now: { clocks.wall }, report: { [weak self] in self?.report($0) },
            clock: { clocks.mono }, monitorFactory: { nil },
            write: { _, _ in throw CocoaError(.fileWriteOutOfSpace) }, send: { _ in .ok() })
        queues.append(queue)
        for expectedCount in [1, 2, 2] {
            _ = await queue.submit(body: eventBody(), generation: queue.generationToken())
            await settleReports()
            XCTAssertEqual(messages.count, expectedCount)
            clocks.advance(60)
        }
        XCTAssertEqual(messages, Array(repeating: "[EventQueue] Event queue storage unavailable: write CocoaError", count: 2))
        XCTAssertTrue(server.recorded.allSatisfy { $0.body["level"] as? String == "error" })
    }

    func testDeliveredConfigurationPauseReportIsSuppressedOnTheNextPause() async throws {
        let queue = queue()
        _ = await queue.submit(body: eventBody(), generation: queue.generationToken())
        await settleReports()
        await queue.flush()
        await settleReports()
        XCTAssertEqual(messages, ["[EventQueue] Event delivery refused by configuration: HTTP 401"])
    }

    func testConfigurationRefusalReportRetriesAfter503ThenStopsAfterDelivery() async throws {
        failFirstReport()
        let queue = queue(enabled: false)
        for expectedCount in [1, 2, 2] {
            _ = await queue.submit(body: eventBody(), generation: queue.generationToken())
            await settleReports()
            XCTAssertEqual(messages.count, expectedCount)
        }
        XCTAssertEqual(messages, Array(repeating: "[EventQueue] Event delivery refused by configuration: HTTP 401", count: 2))
    }

    func testConfigurationPauseAndUnqueuedRefusalShareOneDeliveredType() async throws {
        let first = queue(status: 401)
        let second = queue(status: 403)
        let unqueued = queue(enabled: false, status: 403)
        for queue in [first, second, unqueued] {
            _ = await queue.submit(body: eventBody(), generation: queue.generationToken())
            await settleReports()
        }
        XCTAssertEqual(messages, ["[EventQueue] Event delivery refused by configuration: HTTP 401"])
        XCTAssertEqual(server.recorded.first?.body["extra"] as? [String: String], ["context": "queue paused"])
    }

    func testRedirectWithoutStatusSharesTheRedirectClassButKeeps4xxSeparate() async throws {
        for queue in [queue(redirectWithoutStatus: true), queue(enabled: false, status: 307), queue(status: 401)] {
            _ = await queue.submit(body: eventBody(), generation: queue.generationToken())
            await settleReports()
        }
        XCTAssertEqual(messages, ["[EventQueue] Event delivery refused by configuration: HTTP 3xx",
                                  "[EventQueue] Event delivery refused by configuration: HTTP 401"])
    }

    func testBodyTooLargeReportRetriesAfter503ThenStopsAfterDelivery() async throws {
        failFirstReport()
        let queue = queue(status: 204)
        for expectedCount in [1, 2, 2] {
            _ = await queue.submit(body: eventBody(String(repeating: "x", count: 65_536)), generation: queue.generationToken())
            await settleReports()
            XCTAssertEqual(messages.count, expectedCount)
        }
        XCTAssertEqual(messages, Array(repeating: "[EventQueue] Event too large to persist", count: 2))
    }

    func testUnreadableResponseReportRetriesAcrossOnlineAndDeferredPaths() async throws {
        let attempts = TestRequestRecorder<Void>()
        server.setResponseHandler { request in
            if request.path == "/error" {
                attempts.append(())
                return .init(json: [:], status: attempts.values.count == 1 ? 503 : 200)
            }
            return .init(json: [:], rawBody: Data("not JSON".utf8))
        }
        let queue = unreadableQueue()
        try await onlineUnreadableEvent()
        XCTAssertEqual(messages.count, 1)

        // A different length and decoding error on the deferred path is still the same type.
        server.setResponseHandler { request in
            request.path == "/error" ? .init(json: [:]) : .init(json: [:], rawBody: Data("[]".utf8))
        }
        let reservation = await queue.reserve(body: eventBody(), generation: queue.generationToken())
        await queue.release(try XCTUnwrap(reservation))
        await queue.flush()
        await settleReports()
        XCTAssertEqual(messages.count, 2, "the deferred answer retries the online answer's undelivered report")
        try await onlineUnreadableEvent()
        XCTAssertEqual(messages, Array(repeating: "[EventQueue] Event response unreadable", count: 2))
        let extras = server.recorded.filter { $0.path == "/error" }.map { $0.body["extra"] as? [String: String] }
        XCTAssertEqual(extras, [["length": "8", "error": "DecodingError.dataCorrupted"],
                                ["length": "2", "error": "DecodingError.typeMismatch"]])
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
    }

    private func spendReportBudget() async {
        // Letters remain distinct after fingerprint normalization; numbers do not.
        for suffix in ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j"] {
            await repository.sendErrorMessage(message: "[Budget] \(suffix)", stacktrace: "")
        }
        XCTAssertEqual(messages.count, 10)
    }

    private func assertReportAfterBudgetWindow(message: String, trigger: () async throws -> Void) async throws {
        await spendReportBudget()
        try await trigger()
        await settleReports()
        XCTAssertEqual(messages.count, 10, "no attempt fits in the current minute")
        clocks.advance(60)
        try await trigger()
        await settleReports()
        XCTAssertEqual(messages.count, 11, "the earlier budget rejection must not take the type")
        XCTAssertEqual(messages.last, message)
        try await trigger()
        await settleReports()
        XCTAssertEqual(messages.count, 11, "a successful retry is remembered")
    }

    func testConfigurationPauseReportCanSendAfterBudgetWindowExpires() async throws {
        let queue = queue()
        let reservation = await queue.reserve(body: eventBody(), generation: queue.generationToken())
        await queue.release(try XCTUnwrap(reservation))
        try await assertReportAfterBudgetWindow(message: "[EventQueue] Event delivery refused by configuration: HTTP 401") {
            await queue.flush()
        }
    }

    func testBodyTooLargeReportCanSendAfterBudgetWindowExpires() async throws {
        let queue = queue(status: 204)
        try await assertReportAfterBudgetWindow(message: "[EventQueue] Event too large to persist") {
            _ = await queue.submit(body: eventBody(String(repeating: "x", count: 65_536)), generation: queue.generationToken())
        }
    }

    func testUnreadableResponseReportCanSendAfterBudgetWindowExpires() async throws {
        server.setResponseHandler { request in
            request.path == "/error" ? .init(json: [:]) : .init(json: [:], rawBody: Data("not JSON".utf8))
        }
        _ = unreadableQueue()
        try await assertReportAfterBudgetWindow(message: "[EventQueue] Event response unreadable") {
            try await onlineUnreadableEvent()
        }
    }
}
