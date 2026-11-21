import XCTest
@testable import GravitySDK

/// Design row 8 (N5): any 2xx answer to `/event` is a delivery. A body that cannot be read
/// whole sends one `[EventQueue] Event response unreadable` warning per launch (its length and
/// decoding error type only) and nothing else; an empty body (a 204) sends nothing. The
/// `Content-Type` of the answer is not checked.
final class EventResponseTolerantTests: XCTestCase {
    private let page = PageContext(type: .other, data: [], location: "/tolerant")
    private let warning = "[EventQueue] Event response unreadable"

    override func setUp() {
        super.setUp()
        ReportOnceFlag.unreadableResponse.resetForTests()
    }

    override func tearDown() {
        ReportOnceFlag.unreadableResponse.resetForTests()
        super.tearDown()
    }

    /// An SDK whose queue reports through its own repository to `server`'s `/error`.
    private func reportingSDK(_ fixture: TemporarySDKFixture, server: RecordingServer) async -> GravitySDK {
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let reporter = GravityRepository(urlSession: URLSession(configuration: .ephemeral),
                                         errorEndpoint: URL(string: server.url + "/error")!)
        sdk.offlineEventQueue = EventQueueRegistry.makeQueue(fileURL: fixture.root.appendingPathComponent("events.json"),
            apiKey: fixture.apiKey, report: { _ = reporter.reportEventQueue($0) })
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        return sdk
    }

    /// Records every local log line; `GravityLogger.e` would log the `event failed` error here.
    private func recordLogs(_ sdk: GravitySDK) -> TestRequestRecorder<String> {
        let logs = TestRequestRecorder<String>()
        let level = GravityLogger.logLevel
        GravityLogger.configure(.debug)
        addTeardownBlock { GravityLogger.configure(level) }
        sdk.setLogListener { _, message in logs.append(message) }
        return logs
    }

    func testOnlineUnreadable2xxIsDeliveredWithOneWarning() async throws {
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let sdk = await reportingSDK(fixture, server: server)
        defer { sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil); sdk.setLogListener(nil) }
        sdk.setUser(userId: "known", sessionId: "known-session")
        server.setResponseHandler { request in
            request.path == "/error" ? .init(json: [:])
                : .init(json: [:], rawBody: Data("OK uid=SECRET_UID token=SECRET_TOKEN".utf8), headers: ["Content-Type": "text/plain"])
        }
        let logs = recordLogs(sdk)
        let first = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "a", name: "a")], pageContext: page)
        let second = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "b", name: "b")], pageContext: page)
        XCTAssertNil(first)
        XCTAssertNil(second)
        let pending = await sdk.pendingDeliveries()
        XCTAssertEqual(pending, 0, "a 2xx is a delivery whatever its body")
        _ = await server.waitFor(3)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(server.recorded.filter { $0.path == "/event" }.count, 2, "no retry")
        let reports = server.recorded.filter { $0.path == "/error" }
        XCTAssertEqual(reports.count, 1)
        let report = try XCTUnwrap(reports.first?.body)
        XCTAssertEqual(report["message"] as? String, warning)
        XCTAssertEqual(report["level"] as? String, "warning")
        XCTAssertEqual(report["extra"] as? [String: String],
                       ["length": "36", "error": "DecodingError.dataCorrupted"])
        let raw = String(decoding: reports.first?.rawBody ?? Data(), as: UTF8.self)
        XCTAssertFalse(raw.contains("SECRET"))
        XCTAssertFalse(logs.values.contains { $0.contains("event failed") }, "\(logs.values)")
        XCTAssertEqual(logs.values.filter { $0.hasPrefix(warning) }.count, 1, "one local warning per launch")
        XCTAssertFalse(logs.values.contains { $0.contains("SECRET") })
        await sdk.offlineEventQueue.stop()
    }

    func testOnlineEmpty2xxIsDeliveredWithoutReport() async throws {
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let sdk = await reportingSDK(fixture, server: server)
        defer { sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil); sdk.setLogListener(nil) }
        sdk.setUser(userId: "known", sessionId: "known-session")
        server.setResponseHandler { request in
            switch request.path {
            case "/error": return .init(json: [:])
            case "/event": return .init(json: [:], status: 204, rawBody: Data())
            default: return .init(json: [:], status: 200, rawBody: Data(" \n".utf8))
            }
        }
        let logs = recordLogs(sdk)
        let response = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "a", name: "a")], pageContext: page)
        XCTAssertNil(response)
        // A blank 200 is as empty as a 204.
        server.setResponseHandler { request in
            request.path == "/error" ? .init(json: [:]) : .init(json: [:], rawBody: Data(" \n".utf8))
        }
        let blank = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "b", name: "b")], pageContext: page)
        XCTAssertNil(blank)
        let pending = await sdk.pendingDeliveries()
        XCTAssertEqual(pending, 0)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(server.recorded.filter { $0.path == "/event" }.count, 2)
        XCTAssertEqual(server.recorded.filter { $0.path == "/error" }.count, 0)
        XCTAssertFalse(logs.values.contains { $0.contains("event failed") || $0.hasPrefix(warning) }, "\(logs.values)")
        await sdk.offlineEventQueue.stop()
    }

    /// The answer is read whole, as in 1.3.1: one broken campaign gives no campaigns, and an
    /// anonymous event takes no identity from it; the session it was opening is released.
    func testOnlineAnswerWithBrokenCampaignTakesNoIdentityAndReleasesTheSession() async throws {
        let saved = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(saved, forKey: "gravity_user_id") }
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let sdk = await reportingSDK(fixture, server: server)
        defer { sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil) }
        try await sdk.resetUser()
        let broken = #"{"user":{"uid":"broken-uid","ses":"broken-ses"},"campaigns":[{"campaignId":"good"},{"trigger":"t"}]}"#
        server.setResponseHandler { request in
            request.path == "/error" ? .init(json: [:]) : .init(json: [:], rawBody: Data(broken.utf8))
        }
        let response = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "a", name: "a")], pageContext: page)
        XCTAssertNil(response)
        XCTAssertNil(GravityRepository.instance.sessionManager.snapshot(customUser: nil).user.uid)
        // The session lock is released: the next request runs and takes its answer's identity.
        server.setResponseHandler { request in
            request.path == "/error" ? .init(json: [:])
                : .init(json: ["campaigns": [], "user": ["uid": "next-uid", "ses": "next-ses"]])
        }
        let visit = Task { await GravityRepository.instance.visit(pageContext: self.page, options: Options(), customerUser: nil) }
        let deadline = Task { try await Task.sleep(nanoseconds: 3_000_000_000); visit.cancel() }
        let visited = await visit.value
        deadline.cancel()
        XCTAssertNotNil(visited, "the visit waited on a session lock that was never released")
        XCTAssertEqual(GravityRepository.instance.sessionManager.snapshot(customUser: nil).user.uid, "next-uid")
        let pending = await sdk.pendingDeliveries()
        XCTAssertEqual(pending, 0)
        try await Task.sleep(nanoseconds: 300_000_000)
        let reports = server.recorded.filter { $0.path == "/error" }
        XCTAssertEqual(reports.map { $0.body["message"] as? String }, [warning])
        XCTAssertEqual(reports.first?.body["extra"] as? [String: String],
                       ["length": String(broken.utf8.count), "error": "DecodingError.keyNotFound"])
        await sdk.offlineEventQueue.stop()
    }

    func testOnlineReadableAnswerWithoutJSONContentTypeIsRead() async throws {
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let sdk = await reportingSDK(fixture, server: server)
        defer { sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil) }
        sdk.setUser(userId: "known", sessionId: "known-session")
        let body = #"{"campaigns":[{"campaignId":"c1","trigger":"t"}]}"#
        server.setResponseHandler { request in
            request.path == "/error" ? .init(json: [:])
                : .init(json: [:], rawBody: Data(body.utf8), headers: ["Content-Type": "text/html"])
        }
        let response = await GravityRepository.instance.event(events: [CustomEvent(type: "a", name: "a")], raisedAt: Date(),
            pageContext: page, options: Options(), customerUser: nil)
        XCTAssertEqual(response?.campaigns.map(\.campaignId), ["c1"])
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(server.recorded.filter { $0.path == "/error" }.count, 0)
        await sdk.offlineEventQueue.stop()
    }
}

private final class TolerantQueueReference: @unchecked Sendable { weak var value: OfflineEventQueue? }

/// The deferred path (`GravityRepository.sendDeferredEvent`) with the queue's reports collected.
extension EventResponseTolerantTests {
    private func deferredQueue(_ fixture: TemporarySDKFixture, sink: QueueReportSink) -> OfflineEventQueue {
        let reference = TolerantQueueReference()
        let queue = OfflineEventQueue(fileURL: fixture.root.appendingPathComponent("deferred/events.json"),
            jitter: { 0.5 }, retrySleep: { _ in try await Task.sleep(nanoseconds: UInt64.max) },
            report: sink.add, identityLifetime: EventIdentityLifetime(storage: Prefs.shared),
            monitorFactory: { nil }, send: { entry in
                guard let queue = reference.value else { throw CancellationError() }
                return try await GravityRepository.instance.sendDeferredEvent(entry, apiKey: fixture.apiKey, queue: queue)
            })
        reference.value = queue
        return queue
    }

    private func enqueue(_ queue: OfflineEventQueue, user: String) async throws {
        let body = Data(#"{"sec":"test","device":{},"data":[{"name":"deferred"}],"user":\#(user),"ctx":{},"options":{}}"#.utf8)
        let reservation = await queue.reserve(body: body, generation: queue.generationToken())
        await queue.release(try XCTUnwrap(reservation))
    }

    private func deliverOne(answer: RecordingServer.Response, user: String = #"{"uid":"known-uid","ses":"known-ses"}"#)
        async throws -> (pending: Int, reports: [QueueReport]) {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        defer { sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil) }
        server.setResponseHandler { _ in answer }
        let sink = QueueReportSink()
        let queue = deferredQueue(fixture, sink: sink)
        try await enqueue(queue, user: user)
        await queue.flush()
        XCTAssertEqual(server.recorded.filter { $0.path == "/event" }.count, 1, "control: the event went on the wire")
        let pending = await queue.pendingCount()
        await queue.stop()
        return (pending, sink.reports)
    }

    func testDeferredUnreadable2xxIsDelivered() async throws {
        let result = try await deliverOne(answer: .init(json: [:], rawBody: Data("<html>".utf8), headers: ["Content-Type": "text/html"]))
        XCTAssertEqual(result.pending, 0)
        XCTAssertEqual(result.reports, [.unreadableResponse(length: 6, error: "DecodingError.dataCorrupted")])
    }

    func testDeferredNonObjectJSON2xxIsDelivered() async throws {
        let result = try await deliverOne(answer: .init(json: [:], rawBody: Data("[]".utf8)))
        XCTAssertEqual(result.pending, 0)
        XCTAssertEqual(result.reports, [.unreadableResponse(length: 2, error: "DecodingError.typeMismatch")])
    }

    func testEmpty2xxIsDeliveredWithoutReport() async throws {
        let result = try await deliverOne(answer: .init(json: [:], rawBody: Data()))
        XCTAssertEqual(result.pending, 0)
        XCTAssertEqual(result.reports, [])
        let noContent = try await deliverOne(answer: .init(json: [:], status: 204, rawBody: Data()))
        XCTAssertEqual(noContent.pending, 0)
        XCTAssertEqual(noContent.reports, [])
    }

    /// The first unreadable answer comes to an online `event()`, the second to a queued event:
    /// the two paths share the one warning per launch.
    func testUnreadableResponseWarnsOncePerLaunchAcrossPaths() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let online = QueueReportSink()
        sdk.offlineEventQueue = EventQueueRegistry.makeQueue(fileURL: fixture.root.appendingPathComponent("events.json"),
            apiKey: fixture.apiKey, report: online.add)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        defer { sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil) }
        sdk.setUser(userId: "known", sessionId: "known-session")
        server.setResponseHandler { _ in .init(json: [:], rawBody: Data("<html>".utf8)) }
        let response = await GravityRepository.instance.event(events: [CustomEvent(type: "a", name: "a")], raisedAt: Date(),
            pageContext: page, options: Options(), customerUser: nil)
        XCTAssertNil(response)
        XCTAssertEqual(online.reports, [.unreadableResponse(length: 6, error: "DecodingError.dataCorrupted")],
                       "control: the online answer took the warning")
        await sdk.offlineEventQueue.stop()
        let second = try await deliverOne(answer: .init(json: [:], rawBody: Data("nope".utf8)))
        XCTAssertEqual(second.reports, [], "one unreadable-response warning per launch")
        XCTAssertEqual(second.pending, 0)
    }

    /// An anonymous queued event that binds the device user takes no identity from an answer
    /// it cannot read whole (here one broken campaign next to a user); the lease is released.
    func testDeferredUnreadableAnswerTakesNoIdentity() async throws {
        let saved = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(saved, forKey: "gravity_user_id") }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        try await sdk.resetUser()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        defer { sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil) }
        server.setResponseHandler { _ in .init(json: ["campaigns": [], "user": ["uid": "device-uid", "ses": "device-session"]]) }
        _ = await GravityRepository.instance.visit(pageContext: page, options: Options(), customerUser: nil)
        let sessions = GravityRepository.instance.sessionManager
        XCTAssertEqual(sessions.snapshot(customUser: nil).user.ses, "device-session")
        let broken = #"{"user":{"uid":"device-uid","ses":"server-new-session"},"campaigns":[{"trigger":"t"}]}"#
        server.setResponseHandler { _ in .init(json: [:], rawBody: Data(broken.utf8)) }
        let sink = QueueReportSink()
        let queue = deferredQueue(fixture, sink: sink)
        try await enqueue(queue, user: "{}")
        await queue.flush()
        let event = try XCTUnwrap(server.recorded.last { $0.path == "/event" }?.body)
        XCTAssertEqual((event["user"] as? [String: Any])?["uid"] as? String, "device-uid", "control: the event was bound")
        XCTAssertEqual(sessions.snapshot(customUser: nil).user.ses, "device-session")
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 0)
        XCTAssertEqual(sink.reports, [.unreadableResponse(length: broken.utf8.count, error: "DecodingError.keyNotFound")])
        // Control: the same answer read whole is adopted, and the lease was released.
        let readable = #"{"user":{"uid":"device-uid","ses":"server-new-session"},"campaigns":[]}"#
        server.setResponseHandler { _ in .init(json: [:], rawBody: Data(readable.utf8)) }
        try await enqueue(queue, user: "{}")
        await queue.flush()
        XCTAssertEqual(sessions.snapshot(customUser: nil).user.ses, "server-new-session")
        await queue.stop()
    }
}
