import XCTest
@testable import GravitySDK

/// Who owns a queued `/event` and when a server answer may change the device user, pinned to the
/// reference SDKs (Flutter `snapshotEventUser`/`_eventOwner`/`_sendDeferredEvent`, Android
/// `eventWithQueue`/`sendDeferredEvent`): an event with a known uid or custom identity is replayed
/// as it was stored and its answer never changes the current user; a cold-start body for the
/// stored uid carries the session of that same uid opened in memory before the body was resolved,
/// and never the session of another uid. Only known-user bodies replay byte for byte.
final class QueuedOwnershipParityTests: XCTestCase {
    private let page = PageContext(type: .other, data: [], location: "/ownership")
    private var savedUid: String?

    override func setUp() {
        super.setUp()
        savedUid = UserDefaults.standard.string(forKey: "gravity_user_id")
    }

    override func tearDown() {
        GravitySDK.instance.setUserIdListener(nil)
        UserDefaults.standard.set(savedUid, forKey: "gravity_user_id")
        super.tearDown()
    }

    private var sessions: SessionManager { GravityRepository.instance.sessionManager }

    /// Opens a session for the current device uid as a server answer would.
    private func openSession(uid: String, ses: String) async throws {
        let request = try await sessions.beginRequest(customUser: nil, generation: sessions.generation)
        try sessions.accept(User(uid: uid, ses: ses), for: request)
        sessions.finish(request)
    }

    private func storedEntries(_ fixture: TemporarySDKFixture) -> [OfflineEventQueue.Entry] {
        guard let data = try? Data(contentsOf: fixture.root.appendingPathComponent("events.json")) else { return [] }
        return (try? JSONDecoder().decode([OfflineEventQueue.Entry].self, from: data)) ?? []
    }

    private func user(of body: Data) -> [String: String]? {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        return object?["user"] as? [String: String]
    }

    /// Fails if the UID listener fires during `body`.
    private func expectNoUidChange(_ sdk: GravitySDK, during body: () async throws -> Void) async rethrows {
        let changed = expectation(description: "the current user does not change")
        changed.isInverted = true
        sdk.setUserIdListener { _ in changed.fulfill() }
        try await body()
        await fulfillment(of: [changed], timeout: 0.2)
        sdk.setUserIdListener(nil)
    }

    func testDeferredKnownUidResponseDoesNotChangeCurrentUser() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        try await sdk.restoreUserId("u1")
        try await openSession(uid: "u1", ses: "s1")
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "known", name: "known")], pageContext: page)
        let original = try XCTUnwrap(server.recorded.first)
        XCTAssertEqual(user(of: original.rawBody), ["uid": "u1", "ses": "s1"])
        await sdk.offlineEventQueue.stop()

        server.reset()
        server.setResponseHandler { _ in .init(json: ["campaigns": [], "user": ["uid": "u9", "ses": "s9"]]) }
        await expectNoUidChange(sdk) { await sdk.flushQueue() }

        XCTAssertEqual(server.recorded.map(\.path), ["/event"])
        // A known-user body goes out exactly as it was first sent.
        XCTAssertEqual(server.recorded.first?.rawBody, original.rawBody)
        let uid = await sdk.getUserId()
        XCTAssertEqual(uid, "u1")
        XCTAssertEqual(sessions.snapshot(customUser: nil).user.ses, "s1")
        let pending = await sdk.pendingDeliveries()
        XCTAssertEqual(pending, 0)
        await sdk.offlineEventQueue.stop()
    }

    func testDeferredCustomUserResponseDoesNotChangeDeviceUser() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        try await sdk.restoreUserId("u1")
        try await openSession(uid: "u1", ses: "s1")
        sdk.setUser(userId: "customer", sessionId: "customer-session")
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "custom", name: "custom")], pageContext: page)
        let original = try XCTUnwrap(server.recorded.first)
        XCTAssertEqual(user(of: original.rawBody), ["custom": "customer", "ses": "customer-session"])
        await sdk.offlineEventQueue.stop()

        server.reset()
        server.setResponseHandler { _ in .init(json: ["campaigns": [], "user": ["uid": "u9", "ses": "s9"]]) }
        await expectNoUidChange(sdk) { await sdk.flushQueue() }

        XCTAssertEqual(server.recorded.map(\.path), ["/event"])
        XCTAssertEqual(server.recorded.first?.rawBody, original.rawBody)
        let uid = await sdk.getUserId()
        XCTAssertEqual(uid, "u1")
        XCTAssertEqual(sessions.snapshot(customUser: nil).user.ses, "s1")
        await sdk.offlineEventQueue.stop()
    }

    /// Cold start: the uid is in memory (read from storage), no session yet. A `/visit` owns the
    /// session gate and is answered only after the event is already on disk; the event, raised
    /// with the bare uid, must leave the queue with that visit's session of the same uid.
    func testColdStartQueuedBodyCarriesSessionOfSameStoredUid() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        // The state SessionManager.init leaves on a cold start: the stored uid, no session.
        try await sdk.restoreUserId("u1")
        XCTAssertNil(sessions.snapshot(customUser: nil).user.ses)
        let server = try RecordingServer()
        try await server.start()
        defer { server.releaseHeldResponses(); server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { request in
            request.path.hasSuffix("/visit")
                ? .init(json: ["campaigns": [], "user": ["uid": "u1", "ses": "server-ses"]])
                : .init(json: [:], disconnect: true)
        }
        server.holdNextResponse()
        let visit = Task { await GravityRepository.instance.visit(pageContext: self.page, options: Options(), customerUser: nil) }
        _ = await server.waitFor(1)
        let event = Task { try await sdk.triggerEventNoShow(events: [CustomEvent(type: "cold", name: "cold")], pageContext: self.page) }
        await eventually("the event is not reserved on disk") { self.storedEntries(fixture).count == 1 }
        XCTAssertEqual(storedEntries(fixture).first.flatMap { user(of: $0.body) }, ["uid": "u1"])
        server.releaseHeldResponses()
        _ = await visit.value
        _ = try await event.value
        await sdk.offlineEventQueue.stop()

        XCTAssertEqual(server.recorded.map(\.path), ["/visit", "/event"])
        XCTAssertEqual(user(of: server.recorded[1].rawBody), ["uid": "u1", "ses": "server-ses"])
        let stored = try XCTUnwrap(storedEntries(fixture).first)
        XCTAssertEqual(user(of: stored.body), ["uid": "u1", "ses": "server-ses"])

        // Its replay is a known-user body: sent byte for byte as stored, its answer inert.
        server.reset()
        server.setResponseHandler { _ in .init(json: ["campaigns": [], "user": ["uid": "u9", "ses": "s9"]]) }
        await expectNoUidChange(sdk) { await sdk.flushQueue() }
        XCTAssertEqual(server.recorded.map(\.path), ["/event"])
        XCTAssertEqual(server.recorded.first?.rawBody, stored.body)
        let uid = await sdk.getUserId()
        XCTAssertEqual(uid, "u1")
        await sdk.offlineEventQueue.stop()
    }

    /// A body stored for "u1" without a session never takes the session of a later uid.
    func testQueuedUidBodyDoesNotBorrowSessionOfAnotherUid() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        try await sdk.restoreUserId("u1")
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: [:], disconnect: true) }
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "bare", name: "bare")], pageContext: page)
        await sdk.offlineEventQueue.stop()
        let stored = try XCTUnwrap(storedEntries(fixture).first)
        XCTAssertEqual(user(of: stored.body), ["uid": "u1"])

        try await sdk.restoreUserId("u2")
        try await openSession(uid: "u2", ses: "s2")
        server.reset()
        server.setResponseHandler { _ in .init(json: ["campaigns": [], "user": ["uid": "u9", "ses": "s9"]]) }
        await expectNoUidChange(sdk) { await sdk.flushQueue() }

        XCTAssertEqual(server.recorded.map(\.path), ["/event"])
        XCTAssertEqual(server.recorded.first?.rawBody, stored.body)
        let uid = await sdk.getUserId()
        XCTAssertEqual(uid, "u2")
        XCTAssertEqual(sessions.snapshot(customUser: nil).user.ses, "s2")
        await sdk.offlineEventQueue.stop()
    }
}
