import XCTest
@testable import GravitySDK

final class QueuedEventTransportTests: XCTestCase {
    private let page = PageContext(type: .other, data: [], location: "/transport")

    private func startServer(_ handler: ((RecordingServer.Request) -> RecordingServer.Response)? = nil) async throws -> RecordingServer {
        let server = try RecordingServer()
        try await server.start()
        if let handler { server.setResponseHandler(handler) }
        return server
    }

    private func entry(_ body: Data = eventBody()) -> OfflineEventQueue.Entry {
        OfflineEventQueue.Entry(id: UUID(), createdAt: Date(), body: body)
    }

    func testQueuedEventGoesToProxyUrlCurrentAtSendTime() async throws {
        let a = try await startServer { _ in .init(json: ["campaigns": []], status: 503) }
        defer { a.stop() }
        let b = try await startServer()
        defer { b.stop() }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        // A known owner freezes the body; an anonymous event may legitimately bind
        // the device owner on replay and be re-serialized, so bytes would differ.
        sdk.setUser(userId: "transport-user", sessionId: "transport-session")
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: a.url + "/v2")
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "t", name: "n")], pageContext: page)
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: b.url + "/v2")
        await sdk.flushQueue()
        let sentA = a.recorded.filter { $0.path.hasSuffix("/event") }
        XCTAssertEqual(sentA.count, 1)
        let sentB = b.recorded.filter { $0.path.hasSuffix("/event") }
        XCTAssertEqual(sentB.count, 1)
        XCTAssertEqual(sentB.first?.path, "/v2/event")
        XCTAssertEqual(sentB.first?.rawBody, sentA.first?.rawBody)
        let pending = await sdk.pendingDeliveries()
        XCTAssertEqual(pending, 0)
        await sdk.offlineEventQueue.stop()
    }

    func testStoredEntriesWithLegacyEndpointFieldDecode() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("events.json")
        let legacy: [[String: Any]] = [[
            "id": UUID().uuidString,
            "createdAt": Date().timeIntervalSinceReferenceDate - 60,
            "endpoint": "http://old.invalid/event",
            "body": eventBody().base64EncodedString(),
            "attempts": 2,
            "retryAt": 0,
            "networkFailure": true,
            "queuePause": true
        ]]
        try JSONSerialization.data(withJSONObject: legacy).write(to: file)
        let sender = ScriptedSender([.success(.ok())])
        let queue = OfflineEventQueue(fileURL: file, send: { try await sender.send($0) })
        let pending = await queue.pendingCount()
        XCTAssertEqual(pending, 1)
        await queue.flush()
        let sent = await sender.sent
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.body, eventBody())
        XCTAssertEqual(sent.first?.v, OfflineEventQueue.schema)
        await queue.stop()
    }

    func testEventTransportDoesNotFollowRedirects() async throws {
        let server = try await startServer { request in
            request.path.hasSuffix("/event")
                ? .init(json: [:], status: 307, headers: ["Location": "/elsewhere"])
                : .init(json: ["campaigns": []])
        }
        defer { server.stop() }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url + "/v2")
        let repo = GravityRepository(urlSession: URLSession(configuration: .default))
        defer { repo.invalidateAndCancel() }
        let response = try await repo.sendQueuedEvent(entry(), apiKey: "k")
        XCTAssertEqual(response.status, 307)
        XCTAssertEqual(server.recorded.map(\.path), ["/v2/event"])
    }

    func testRetryAfterHeaderIsReturned() async throws {
        let server = try await startServer { _ in
            .init(json: [:], status: 429, headers: ["Retry-After": "120"])
        }
        defer { server.stop() }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url + "/v2")
        let repo = GravityRepository(urlSession: URLSession(configuration: .default))
        defer { repo.invalidateAndCancel() }
        let response = try await repo.sendQueuedEvent(entry(), apiKey: "k")
        XCTAssertEqual(response.status, 429)
        XCTAssertEqual(response.retryAfter, ["120"])
        XCTAssertEqual(response.contentType, "application/json")
    }

    func testQueuedBodyKeysMatchOnlineBody() async throws {
        let server = try await startServer { _ in .init(json: ["campaigns": []], status: 503) }
        defer { server.stop() }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url + "/v2")
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "t", name: "n")], pageContext: page)
        await sdk.offlineEventQueue.stop()
        let stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self,
            from: Data(contentsOf: fixture.root.appendingPathComponent("events.json")))
        XCTAssertEqual(stored.count, 1)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(stored.first?.body)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["sec", "device", "data", "user", "ctx", "options"])
        let raw = try XCTUnwrap(String(data: Data(contentsOf: fixture.root.appendingPathComponent("events.json")), encoding: .utf8))
        XCTAssertFalse(raw.contains("\"endpoint\""), "the address is a route, never stored")
    }

    func testRecoveryNotificationOnlyForSuccessfulResponse() async throws {
        let status = TestRequestRecorder<Int>()
        status.append(503)
        let server = try await startServer { _ in .init(json: ["campaigns": []], status: status.values.last!) }
        defer { server.stop() }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url + "/v2")
        let repo = GravityRepository(urlSession: URLSession(configuration: .default))
        defer { repo.invalidateAndCancel() }
        let posts = TestRequestRecorder<Int>()
        let observer = NotificationCenter.default.addObserver(forName: .gravitySDKRequestSucceeded, object: nil, queue: nil) { _ in
            posts.append(1)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let failed = try await repo.sendQueuedEvent(entry(), apiKey: "k")
        XCTAssertEqual(failed.status, 503)
        XCTAssertTrue(posts.values.isEmpty, "a non-2xx answer must not announce recovery")
        status.append(200)
        let delivered = try await repo.sendQueuedEvent(entry(), apiKey: "k")
        XCTAssertEqual(delivered.status, 200)
        XCTAssertEqual(posts.values.count, 1, "control: a 2xx answer announces recovery once")
    }

    func testInvalidProxyUrlThrowsInvalidURL() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: "not a url")
        let repo = GravityRepository(urlSession: URLSession(configuration: .default))
        defer { repo.invalidateAndCancel() }
        do {
            _ = try await repo.sendQueuedEvent(entry(), apiKey: "k")
            XCTFail("an invalid proxyUrl must not send")
        } catch NetworkError.invalidURL(let value) {
            XCTAssertEqual(value, "not a url/event")
        }
    }

    func testOnlyEventRequestsUseTheRedirectFreeSession() async throws {
        let server = try await startServer { request in
            request.path.hasSuffix("/elsewhere")
                ? .init(json: ["data": []])
                : .init(json: [:], status: 307, headers: ["Location": "/elsewhere"])
        }
        defer { server.stop() }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url + "/v2")
        let repo = GravityRepository(urlSession: URLSession(configuration: .default))
        defer { repo.invalidateAndCancel() }
        _ = await repo.chooseBySelectorWithDetails(selector: "s", options: Options(), contentSettings: ContentSettings(), pageContext: page)
        XCTAssertEqual(server.recorded.map(\.path), ["/v2/choose", "/elsewhere"], "/choose keeps the shared session behaviour")
    }
}
