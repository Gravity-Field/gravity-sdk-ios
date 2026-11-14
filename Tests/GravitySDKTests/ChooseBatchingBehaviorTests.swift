import XCTest
@testable import GravitySDK

/// Batched `/choose` together with the 1.4.0 process configuration and offline queue, through the
/// public API against a loopback server.
final class ChooseBatchingBehaviorTests: XCTestCase {
    private var fixture: TemporarySDKFixture!
    private var server: RecordingServer!
    private var savedUID: String?
    private let page = PageContext(type: .other, data: [], location: "/batching")

    override func setUp() async throws {
        savedUID = UserDefaults.standard.string(forKey: "gravity_user_id")
        fixture = TemporarySDKFixture(apiKey: "batching", section: "batching")
        server = try RecordingServer()
        try await server.start()
    }

    override func tearDown() async throws {
        await GravitySDK.waitForDeliveryTransitionForTests()
        if GravitySDK.isInitialized { await GravitySDK.instance.offlineEventQueue.stop() }
        GravitySDK.instance.setOptions(options: nil, contentSettings: nil, proxyUrl: nil)
        server.stop()
        fixture = nil
        UserDefaults.standard.set(savedUID, forKey: "gravity_user_id")
    }

    func testSettingsSetBeforeInitializeReachTheBatchedRequest() async throws {
        let saved = GravitySDK.makeUninitializedPlaceholder()
        saved.setOptions(options: Options(isReturnCounter: true),
            contentSettings: ContentSettings(skusOnly: true), proxyUrl: server.url + "/proxy")
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let sdk = fixture.initialize(repository: repo)
        await sdk.offlineEventQueue.stop()

        async let selector = sdk.getContentBySelector(selector: "a", pageContext: page)
        async let campaign = sdk.getContentByCampaignId("101", page)
        try await awaitChooseWaiters(repo, 2)
        clock.advance(10)
        _ = await (selector, campaign)

        let posts = server.recorded.filter { $0.path.hasSuffix("/choose") }
        XCTAssertEqual(posts.map(\.path), ["/proxy/choose"])
        let body = try XCTUnwrap(posts.first?.body)
        XCTAssertEqual((body["options"] as? [String: Any])?["isReturnCounter"] as? Bool, true)
        let data = try XCTUnwrap(body["data"] as? [[String: Any]])
        XCTAssertEqual(data.count, 2)
        for item in data { XCTAssertEqual((item["option"] as? [String: Any])?["skusOnly"] as? Bool, true) }
    }

    func testProxyChangedDuringTheWindowReceivesTheBatch() async throws {
        let replacement = try RecordingServer()
        try await replacement.start()
        defer { replacement.stop() }
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let sdk = fixture.initialize(repository: repo, proxyUrl: server.url)
        await sdk.offlineEventQueue.stop()

        async let selector = sdk.getContentBySelector(selector: "a", pageContext: page)
        async let campaign = sdk.getContentByCampaignId("101", page)
        try await awaitChooseWaiters(repo, 2)
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: replacement.url)
        clock.advance(10)
        _ = await (selector, campaign)

        XCTAssertTrue(server.recorded.filter { $0.path.hasSuffix("/choose") }.isEmpty, "Nothing reaches the old route")
        XCTAssertEqual(replacement.recorded.map(\.path), ["/choose"])
    }

    func testProxyChangedWhileWaitingForTheSessionReceivesTheRequest() async throws {
        let replacement = try RecordingServer()
        try await replacement.start()
        defer { replacement.stop() }
        let repo = GravityRepository(urlSession: .shared)
        let sdk = fixture.initialize(repository: repo, proxyUrl: server.url)
        await sdk.offlineEventQueue.stop()
        try repo.sessionManager.resetUser()
        server.holdNextResponse()
        defer { server.releaseHeldResponses() }

        // The cold first request opens the session; the second waits for it before sending.
        async let opening = sdk.getContentBySelectorWithDetails(selector: "first", pageContext: page)
        _ = await server.waitFor(1)
        async let waiting = sdk.getContentBySelectorWithDetails(selector: "second", pageContext: page)
        try await Task.sleep(nanoseconds: 200_000_000)
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: replacement.url)
        server.releaseHeldResponses()
        _ = await (opening, waiting)

        XCTAssertEqual(server.recorded.map(\.path), ["/choose"])
        XCTAssertEqual(replacement.recorded.map(\.path), ["/choose"])
        let data = replacement.recorded.first?.body["data"] as? [[String: Any]]
        XCTAssertEqual(data?.first?["selector"] as? String, "second")
    }

    /// Like Flutter: a request parked behind the cold session goes with the session it opens.
    func testRequestThatWentStaleWhileParkedGoesWithTheCurrentSession() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let sdk = fixture.initialize(repository: repo, proxyUrl: server.url)
        await sdk.offlineEventQueue.stop()
        try repo.sessionManager.resetUser()
        server.setResponseHandler { _ in .init(json: ["user": ["uid": "u", "ses": "s"], "data": []]) }
        server.holdNextResponse()
        defer { server.releaseHeldResponses() }

        async let opening = sdk.getContentBySelectorWithDetails(selector: "first", pageContext: page)
        _ = await server.waitFor(1)
        async let batched = sdk.getContentBySelector(selector: "a", pageContext: page)
        async let raw = sdk.getContentBySelectorWithDetails(selector: "b", pageContext: page)
        try await awaitChooseWaiters(repo, 1)
        clock.advance(10)
        try await Task.sleep(nanoseconds: 200_000_000)
        sdk.setUser(userId: "custom", sessionId: "custom-session")
        server.releaseHeldResponses()
        _ = await (opening, batched, raw)

        let users = server.recorded.map { $0.body["user"] as? [String: Any] ?? [:] }
        XCTAssertEqual(users.count, 3, "The opening request and the two parked ones")
        for user in users.dropFirst() {
            XCTAssertEqual(user["ses"] as? String, "s", "A parked request goes with the opened session, not as a new anonymous user: \(user)")
        }
    }

    func testSuccessfulBatchedChooseWakesTheOfflineQueue() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let sdk = fixture.initialize(repository: repo, proxyUrl: server.url)
        await sdk.offlineEventQueue.stop()
        let wakes = TestRequestRecorder<Int>()
        let observer = NotificationCenter.default.addObserver(forName: .gravitySDKRequestSucceeded,
            object: nil, queue: nil) { _ in wakes.append(1) }
        defer { NotificationCenter.default.removeObserver(observer) }

        async let selector = sdk.getContentBySelector(selector: "a", pageContext: page)
        async let campaign = sdk.getContentByCampaignId("101", page)
        try await awaitChooseWaiters(repo, 2)
        clock.advance(10)
        _ = await (selector, campaign)

        XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 1)
        XCTAssertEqual(wakes.values.count, 1, "One successful batched POST wakes the queue once")
    }

    func testRepeatedInitializeDuringTheWindowDropsPendingCallsOfTheOldInstance() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let old = fixture.initialize(repository: repo, proxyUrl: server.url)
        await old.offlineEventQueue.stop()

        async let selector = old.getContentBySelector(selector: "a", pageContext: page)
        async let campaign = old.getContentByCampaignId("101", page)
        try await awaitChooseWaiters(repo, 2)
        let replacement = TemporarySDKFixture(apiKey: "replacement", section: "replacement")
        let next = replacement.initialize(repository: repo)
        await next.offlineEventQueue.stop()
        clock.advance(10)
        let results = await (selector, campaign)

        XCTAssertNil(results.0)
        XCTAssertNil(results.1)
        XCTAssertTrue(server.recorded.filter { $0.path == "/choose" }.isEmpty)
    }
}
