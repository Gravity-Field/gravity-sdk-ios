import XCTest
@testable import GravitySDK

/// Row 6 and decisions 1, 2, 4, 5: 401, 403, 404, 407 and 3xx on `/event` pause the whole queue
/// (60 s … 1 h) without counting on the first refusal, reported at most once per launch by the
/// repository; an undelivered report may repeat. A new key or section,
/// a new `proxyUrl` and a host flush end the pause; a repeated `initialize` with the same key
/// and section, a settings change and a disabled queue's flush do not.
/// A /event delivery also ends the pause; a repeated refusal after another /event delivery
/// within ten minutes drops that entry as rejected.
final class OfflineQueueConfigurationPauseTests: XCTestCase {
    private var root: URL!
    private var file: URL { root.appendingPathComponent("events.json") }
    private let clocks = TestClocks()
    private let sink = QueueReportSink()
    private let page = PageContext(type: .other, data: [], location: "/configuration-pause")

    override func setUpWithError() throws {
        GravityRepository.instance.resetErrorReportsForTests()
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        EventQueueRegistry.rootOverrideForTests = nil
        if GravitySDK.isInitialized { GravitySDK.instance.proxyUrl = nil }
        GravityRepository.instance.resetErrorReportsForTests()
        try? FileManager.default.removeItem(at: root)
    }

    private func queue(_ sender: ScriptedSender, settings: OfflineQueueConfiguration? = nil) -> OfflineEventQueue {
        let clocks = clocks
        return OfflineEventQueue(fileURL: file, settings: { settings?.value ?? OfflineQueueSettings() },
            now: { clocks.wall }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) }, report: sink.add,
            clock: { clocks.mono }, monitorFactory: { nil }, send: { try await sender.send($0) })
    }

    private func write(_ names: [String]) throws {
        let entries = names.map { OfflineEventQueue.Entry(id: UUID(), createdAt: clocks.wall, body: eventBody($0)) }
        try JSONEncoder().encode(entries).write(to: file)
    }

    private func stored() throws -> [OfflineEventQueue.Entry] {
        try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
    }

    private func startServer(_ handler: @escaping (RecordingServer.Request) -> RecordingServer.Response) async throws -> RecordingServer {
        let server = try RecordingServer()
        try await server.start()
        server.setResponseHandler(handler)
        return server
    }

    private func eventCount(_ server: RecordingServer) -> Int {
        server.recorded.filter { $0.path.hasSuffix("/event") }.count
    }

    // MARK: - The pause

    func test401PausesWholeQueueAndKeepsEntries() async throws {
        try write(["a", "b"])
        let sender = ScriptedSender(fallback: .success(.status(401)))
        let q = queue(sender)
        await q.start()
        let sends = await sender.count
        XCTAssertEqual(sends, 1, "B is not sent: the whole queue waits")
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 2)
        XCTAssertEqual(try stored().map(\.attempts), [0, 0], "a configuration failure is no attempt")
        XCTAssertEqual(try stored().map(\.firstServerFailureAt), [nil, nil])
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .configuration)
        let remaining = await q.pauseRemainingForTests()
        XCTAssertEqual(remaining, 60, accuracy: 0.001)
        XCTAssertEqual(sink.reports, [.configurationPause(status: 401)])
        clocks.advance(60)
        await q.start() // the timer's wake-up
        let again = await sender.count
        XCTAssertEqual(again, 2)
        let next = await q.pauseRemainingForTests()
        XCTAssertEqual(next, 120, accuracy: 0.001, "the ladder moves on")
        XCTAssertEqual(sink.reports, [.configurationPause(status: 401), .configurationPause(status: 401)],
                       "each new pause reaches the repository, which owns launch deduplication")
        await q.stop()
    }

    func testConfigurationReportsReachTheRepositoryAcrossQueues() async throws {
        try write(["a"])
        let first = queue(ScriptedSender(fallback: .success(.status(403))))
        await first.flush()
        await first.stop()
        let other = root.appendingPathComponent("other.json")
        try JSONEncoder().encode([OfflineEventQueue.Entry(id: UUID(), createdAt: clocks.wall, body: eventBody())]).write(to: other)
        let clocks = clocks
        let second = OfflineEventQueue(fileURL: other, now: { clocks.wall }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) }, report: sink.add,
            clock: { clocks.mono }, monitorFactory: { nil }, send: { _ in .status(401) })
        await second.flush()
        let kind = await second.pauseKindForTests()
        XCTAssertEqual(kind, .configuration)
        XCTAssertEqual(sink.reports, [.configurationPause(status: 403), .configurationPause(status: 401)])
        await second.stop()
    }

    func testEveryConfigurationStatusKeepsTheEntry() async throws {
        for status in [401, 403, 404, 407, 301, 302, 307, 308] {
            try write(["a"])
            let q = queue(ScriptedSender(fallback: .success(.status(status))))
            await q.flush()
            let pending = await q.pendingCount()
            XCTAssertEqual(pending, 1, "status \(status)")
            XCTAssertEqual(try stored()[0].attempts, 0, "status \(status)")
            let kind = await q.pauseKindForTests()
            XCTAssertEqual(kind, .configuration, "status \(status)")
            await q.stop()
        }
    }

    func testRedirectFailureFromURLSessionIsConfiguration() async throws {
        try write(["a"])
        let q = queue(ScriptedSender(fallback: .failure(URLError(.httpTooManyRedirects))))
        await q.flush()
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 1)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .configuration)
        await q.stop()
    }

    func testOnlineConfigurationFailureStaysQueued() async throws {
        let sender = ScriptedSender([.success(.status(403))], fallback: .success(.ok()))
        let q = queue(sender)
        let result = await q.submit(body: eventBody(), generation: q.generationToken())
        XCTAssertNil(result)
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 1, "decision 5: the online event waits in the queue")
        XCTAssertEqual(try stored()[0].attempts, 0)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .configuration)
        XCTAssertEqual(sink.reports, [.configurationPause(status: 403)])
        await q.stop()
    }

    func testUnqueuedConfigurationFailureIsRefusedWithoutPause() async throws {
        let config = OfflineQueueConfiguration()
        config.value = try OfflineQueueSettings(enabled: false)
        let q = queue(ScriptedSender(fallback: .success(.status(401))), settings: config)
        _ = await q.submit(body: eventBody(), generation: q.generationToken())
        let kind = await q.pauseKindForTests()
        XCTAssertNil(kind, "an event sent without the queue pauses nothing")
        XCTAssertEqual(sink.reports, [.configurationRefused(status: 401)])
        let message = QueueReport.configurationRefused(status: 401).diagnostic.message
        XCTAssertFalse(message.lowercased().contains("pause"), message)
        await q.stop()
    }

    func testFlushLiftsConfigurationPause() async throws {
        try write(["a"])
        let sender = ScriptedSender([.success(.status(401))], fallback: .success(.ok()))
        let q = queue(sender)
        await q.flush()
        await q.flush()
        let sends = await sender.count
        let pending = await q.pendingCount()
        XCTAssertEqual(sends, 2)
        XCTAssertEqual(pending, 0)
        await q.stop()
    }

    func testFlushKeepsTheConfigurationStep() async throws {
        try write(["a"])
        let q = queue(ScriptedSender(fallback: .success(.status(401))))
        await q.flush()
        await q.flush()
        let remaining = await q.pauseRemainingForTests()
        XCTAssertEqual(remaining, 120, accuracy: 0.001, "only a delivery restarts the configuration ladder")
        await q.stop()
    }

    func testFlushWithQueueDisabledKeepsPauses() async throws {
        try write(["a"])
        let config = OfflineQueueConfiguration()
        let sender = ScriptedSender([.success(.status(503))], fallback: .success(.ok()))
        let q = queue(sender, settings: config)
        await q.flush()
        let paused = await q.pauseKindForTests()
        XCTAssertEqual(paused, .server)
        config.value = try OfflineQueueSettings(enabled: false)
        await q.flush()
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .server, "a disabled queue's flush returns before lifting any pause")
        config.value = OfflineQueueSettings()
        await q.settingsChanged()
        let sends = await sender.count
        XCTAssertEqual(sends, 1, "re-enabling the queue does not skip the server pause")
        await q.stop()
    }

    func testSettingsChangeEndsOnlyNetworkPause() async throws {
        try write(["a"])
        let config = OfflineQueueConfiguration()
        let sender = ScriptedSender([.success(.status(503)), .failure(URLError(.notConnectedToInternet))],
                                    fallback: .success(.ok()))
        let q = queue(sender, settings: config)
        await q.start()
        config.value = try OfflineQueueSettings(maxEntries: 400)
        await q.settingsChanged()
        let during = await sender.count
        XCTAssertEqual(during, 1, "a server pause outlives a settings change")
        clocks.advance(5)
        await q.start()
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .network)
        await q.settingsChanged()
        let sends = await sender.count
        let pending = await q.pendingCount()
        XCTAssertEqual(sends, 3, "a settings change ends a network pause")
        XCTAssertEqual(pending, 0)
        await q.stop()
    }

    // MARK: - What a new setup changes

    func testConfigurationChangeEndsConfigurationAndNetworkPausesOnly() async throws {
        try write(["a"])
        let sender = ScriptedSender([.success(.status(401)), .failure(URLError(.timedOut)), .success(.status(503))],
                                    fallback: .success(.ok()))
        let q = queue(sender)
        await q.start()
        await q.configurationChanged()
        let afterConfiguration = await q.pauseKindForTests()
        XCTAssertEqual(afterConfiguration, .network, "the configuration pause ended and the next send failed on the network")
        await q.configurationChanged()
        let afterNetwork = await q.pauseKindForTests()
        XCTAssertEqual(afterNetwork, .server)
        await q.configurationChanged()
        let sends = await sender.count
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(sends, 3, "a server pause stays")
        XCTAssertEqual(kind, .server)
        await q.stop()
    }

    func testConfigurationChangeKeepsRetryAfter() async throws {
        try write(["a"])
        let sender = ScriptedSender([.success(.status(503, retryAfter: "120"))], fallback: .success(.ok()))
        let q = queue(sender)
        await q.start()
        await q.configurationChanged()
        let sends = await sender.count
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(kind, .retryAfter)
        await q.stop()
    }

    /// S9: a configuration answer to a send begun before the change is the old setup's.
    func testStaleConfigurationAnswerSetsNoPause() async throws {
        try write(["a", "b"])
        let gate = GatedSender()
        let clocks = clocks
        let q = OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) }, report: sink.add,
            clock: { clocks.mono }, monitorFactory: { nil }, send: { try await gate.send($0) })
        let flush = Task { await q.flush() }
        await eventually { await gate.waiting == 1 }
        q.markConfigurationChange()
        await gate.release(.success(.status(401)))
        await eventually { await gate.waiting == 1 }
        await gate.release(.success(.ok()))
        await flush.value
        let kind = await q.pauseKindForTests()
        XCTAssertNil(kind, "the old route's 401 sets no pause")
        XCTAssertEqual(sink.reports, [])
        let names = await gate.sent.map { String(decoding: $0.body, as: UTF8.self) }
        XCTAssertEqual(names.count, 2, "the pass goes on to B")
        XCTAssertTrue(names[1].contains("\"b\""))
        XCTAssertEqual(try stored().map(\.attempts), [0], "A stays, not counted")
        await q.stop()
    }

    func testStaleOnlineConfigurationAnswerKeepsTheEntryWithoutPause() async throws {
        let gate = GatedSender()
        let clocks = clocks
        let q = OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 },
            retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) }, report: sink.add,
            clock: { clocks.mono }, monitorFactory: { nil }, send: { try await gate.send($0) })
        let submit = Task { await q.submit(body: eventBody(), generation: q.generationToken()) }
        await eventually { await gate.waiting == 1 }
        q.markConfigurationChange()
        await gate.release(.success(.status(404)))
        _ = await submit.value
        let kind = await q.pauseKindForTests()
        let pending = await q.pendingCount()
        XCTAssertNil(kind)
        XCTAssertEqual(pending, 1, "the online entry stays for the woken pass")
        XCTAssertEqual(sink.reports, [])
        await q.stop()
    }

    func testSetOptionsMarksTheConfigurationChangeSynchronously() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let before = sdk.offlineEventQueue.configurationToken()
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: "https://a.test/v2")
        XCTAssertNotEqual(sdk.offlineEventQueue.configurationToken(), before, "bumped before setOptions returns")
        let same = sdk.offlineEventQueue.configurationToken()
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: "https://a.test/v2")
        XCTAssertEqual(sdk.offlineEventQueue.configurationToken(), same, "the same route again changes nothing")
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil)
        let removed = sdk.offlineEventQueue.configurationToken()
        XCTAssertNotEqual(removed, same, "removing the proxy is a route change")
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil)
        XCTAssertEqual(sdk.offlineEventQueue.configurationToken(), removed, "nil after nil changes nothing")
    }

    func testRemovingTheProxyLiftsTheConfigurationPause() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let q = queue(ScriptedSender(fallback: .success(.status(401))))
        sdk.offlineEventQueue = q
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: "https://a.test/v2")
        try write(["a"])
        await q.flush()
        let paused = await q.pauseKindForTests()
        XCTAssertEqual(paused, .configuration)
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil)
        let kind = await q.pauseKindForTests()
        XCTAssertNil(kind, "nil after a proxy is a new route")
        XCTAssertNil(sdk.proxyUrl)
        await q.stop()
    }

    // MARK: - proxyUrl (wire)

    func testRedirectOnEventPausesQueueAndKeepsEntry() async throws {
        let server = try await startServer { request in
            request.path.hasSuffix("/event")
                ? .init(json: [:], status: 307, headers: ["Location": "/elsewhere"])
                : .init(json: ["campaigns": []])
        }
        defer { server.stop() }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let q = EventQueueRegistry.makeQueue(fileURL: fixture.root.appendingPathComponent("redirect.json"),
                                             apiKey: fixture.apiKey, report: sink.add)
        sdk.offlineEventQueue = q
        sdk.setUser(userId: "redirect-user", sessionId: "redirect-session")
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url + "/v2")
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "t", name: "n")], pageContext: page)
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 1)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .configuration)
        XCTAssertEqual(server.recorded.filter { $0.path.hasSuffix("/event") }.map(\.path), ["/v2/event"])
        XCTAssertFalse(server.recorded.contains { $0.path.hasSuffix("/elsewhere") }, "the redirect is not followed")
        XCTAssertEqual(sink.reports, [.configurationPause(status: 307)])
        await q.stop()
    }

    func testProxyUrlChangeLiftsConfigurationPause() async throws {
        let a = try await startServer { request in
            request.path.hasSuffix("/event") ? .init(json: [:], status: 401) : .init(json: ["campaigns": []])
        }
        defer { a.stop() }
        let b = try await startServer { _ in .init(json: ["campaigns": []]) }
        defer { b.stop() }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let q = EventQueueRegistry.makeQueue(fileURL: fixture.root.appendingPathComponent("route.json"),
                                             apiKey: fixture.apiKey, report: sink.add)
        sdk.offlineEventQueue = q
        await q.start()
        sdk.setUser(userId: "route-user", sessionId: "route-session")
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: a.url + "/v2")
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "t", name: "n")], pageContext: page)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .configuration)
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: b.url + "/v2")
        let deadline = Date().addingTimeInterval(1)
        while eventCount(b) == 0 && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(eventCount(b), 1, "the new route gets the queued event within 1 s")
        await eventually { await q.pendingCount() == 0 }
        await q.stop()
    }

    func testSameProxyUrlAgainKeepsTheConfigurationPause() async throws {
        let server = try await startServer { request in
            request.path.hasSuffix("/event") ? .init(json: [:], status: 401) : .init(json: ["campaigns": []])
        }
        defer { server.stop() }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let q = EventQueueRegistry.makeQueue(fileURL: fixture.root.appendingPathComponent("same.json"),
                                             apiKey: fixture.apiKey, report: sink.add)
        sdk.offlineEventQueue = q
        sdk.setUser(userId: "same-user", sessionId: "same-session")
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url + "/v2")
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "t", name: "n")], pageContext: page)
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url + "/v2")
        await q.start()
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .configuration, "the same route again lifts nothing")
        XCTAssertEqual(eventCount(server), 1)
        await q.stop()
    }

    func testSetOptionsWithNilProxyUrlRemovesIt() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: "https://proxy.test/v2")
        sdk.setOptions(options: Options(), contentSettings: nil, proxyUrl: nil)
        XCTAssertNil(sdk.proxyUrl, "nil removes the proxy, as on Android and in 1.3.1")
    }

    // MARK: - initialize

    private func makeSDK(_ apiKey: String, _ section: String = "s") -> GravitySDK {
        let store = VisibleImpressionStore(fileURL: root.appendingPathComponent("wrimp-\(apiKey)-\(section).json"))
        return GravitySDK(apiKey: apiKey, section: section, gravityEventCallback: nil,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil, visibleImpressionStore: store)
    }

    private func initialize(_ sdk: GravitySDK) async {
        GravitySDK.initialize(sdk)
        await GravitySDK.waitForDeliveryTransitionForTests()
    }

    func testInitializeKeepsProxyUrl() async throws {
        EventQueueRegistry.rootOverrideForTests = root
        let first = makeSDK("proxy-key")
        await initialize(first)
        first.setOptions(options: nil, contentSettings: nil, proxyUrl: "https://proxy.test/v2")
        await initialize(makeSDK("proxy-key"))
        XCTAssertEqual(GravitySDK.instance.proxyUrl, "https://proxy.test/v2")
        await initialize(makeSDK("other-key"))
        XCTAssertEqual(GravitySDK.instance.proxyUrl, "https://proxy.test/v2", "a new key keeps the route too")
        await GravitySDK.instance.offlineEventQueue.stop()
    }

    func testRepeatedInitializeWithSameKeyKeepsConfigurationPauseAndOneQueue() async throws {
        EventQueueRegistry.rootOverrideForTests = root
        let server = try await startServer { request in
            request.path.hasSuffix("/event") ? .init(json: [:], status: 401) : .init(json: ["campaigns": []])
        }
        defer { server.stop() }
        let sdk = makeSDK("same-key")
        await initialize(sdk)
        let first = sdk.offlineEventQueue
        XCTAssertTrue(first.fileURL.path.hasPrefix(root.path), "the namespace file lives under the override")
        sdk.setUser(userId: "same-key-user", sessionId: "same-key-session")
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url + "/v2")
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "t", name: "n")], pageContext: page)
        let paused = await first.pauseKindForTests()
        XCTAssertEqual(paused, .configuration)
        await initialize(makeSDK("same-key"))
        XCTAssertTrue(GravitySDK.instance.offlineEventQueue === first)
        try await Task.sleep(nanoseconds: 500_000_000)
        let kind = await first.pauseKindForTests()
        XCTAssertEqual(kind, .configuration, "the same key and section change nothing for the server")
        XCTAssertEqual(eventCount(server), 1)
        await first.stop()
    }

    func testInitializeWithAnotherKeyAndBackLiftsConfigurationPause() async throws {
        EventQueueRegistry.rootOverrideForTests = root
        let statuses = TestRequestRecorder<Int>()
        statuses.append(401)
        let server = try await startServer { request in
            request.path.hasSuffix("/event") ? .init(json: ["campaigns": []], status: statuses.values.last!) : .init(json: ["campaigns": []])
        }
        defer { server.stop() }
        let sdk = makeSDK("k1")
        await initialize(sdk)
        let k1 = sdk.offlineEventQueue
        sdk.setUser(userId: "k1-user", sessionId: "k1-session")
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url + "/v2")
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "t", name: "n")], pageContext: page)
        let paused = await k1.pauseKindForTests()
        XCTAssertEqual(paused, .configuration)
        statuses.append(200)
        await initialize(makeSDK("k2"))
        await initialize(makeSDK("k1"))
        XCTAssertTrue(GravitySDK.instance.offlineEventQueue === k1)
        await eventually("k1's entry goes out once k1 is back") { await k1.pendingCount() == 0 }
        XCTAssertEqual(eventCount(server), 2)
        await k1.stop()
    }
}

/// Holds each send until the test releases it with a result.
private actor GatedSender {
    private(set) var sent: [OfflineEventQueue.Entry] = []
    private var pending: [CheckedContinuation<Result<EventDeliveryResponse, Error>, Never>] = []
    var waiting: Int { pending.count }

    func send(_ entry: OfflineEventQueue.Entry) async throws -> EventDeliveryResponse {
        sent.append(entry)
        let result = await withCheckedContinuation { pending.append($0) }
        return try result.get()
    }

    func release(_ result: Result<EventDeliveryResponse, Error>) {
        guard !pending.isEmpty else { return }
        pending.removeFirst().resume(returning: result)
    }
}
