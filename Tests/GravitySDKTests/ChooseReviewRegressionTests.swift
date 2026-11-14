import XCTest
import SwiftUI
@testable import GravitySDK

final class ChooseReviewRegressionTests: XCTestCase {
    private var savedUID: String?
    override func setUp() { super.setUp(); savedUID = UserDefaults.standard.string(forKey: "gravity_user_id") }
    override func tearDown() { UserDefaults.standard.set(savedUID, forKey: "gravity_user_id"); super.tearDown() }
    private let page = PageContext(type: .other, data: [], location: "/review")
    func testStalePresentationCannotJoinAfterInvalidation() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        _ = fixture.initialize(repository: repo, proxyUrl: server.url)
        let generation = repo.sessionManager.generation
        repo.sessionManager.invalidate()
        let completed = expectation(description: "stale enqueue rejects before clock advances")
        let task = Task {
            let result = await repo.chooseByCampaignId(campaignId: "stale", options: Options(), contentSettings: ContentSettings(),
                pageContext: self.page, identityGeneration: generation, presentation: true)
            XCTAssertNil(result)
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 1)
        XCTAssertTrue(clock.deadlines.isEmpty)
        XCTAssertEqual(repo.pendingChooseWaiterCount, 0)
        XCTAssertTrue(server.recorded.isEmpty)
        task.cancel()
        await task.value
    }

    func testDispatchedOldInstanceAnalyticsKeepServerUidAfterReplacement() async throws {
        for event in [false, true] {
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize()
            try await sdk.resetUser()
            let server = try RecordingServer()
            try await server.start()
            defer { server.releaseHeldResponses(); server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            server.holdNextResponse()
            let task = event
                ? try XCTUnwrap(sdk.triggerEventTask(events: [], pageContext: page))
                : try XCTUnwrap(sdk.trackViewTask(pageContext: page))
            _ = await server.waitFor(1)
            let nextFixture = TemporarySDKFixture()
            let next = nextFixture.initialize()
            server.releaseHeldResponses()
            await task.value
            let uid = await next.getUserId()
            XCTAssertEqual(uid, "server-uid", event ? "event" : "visit")
        }
    }
    func testCustomWithDetailsResponseIsDiscardedAfterUserChange() async throws {
        for route in ["selector", "campaign", "group"] {
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize()
            let server = try RecordingServer()
            try await server.start()
            defer { server.releaseHeldResponses(); server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            sdk.setUser(userId: "original", sessionId: "original-session")
            server.reset(campaigns: [["campaignId": "campaign"]], content: [["campaignId": "campaign"]])
            server.holdNextResponse()
            let task = Task { () -> Bool in
                if route == "selector" { return await sdk.getContentBySelectorWithDetails(selector: "selector", pageContext: self.page) == nil }
                if route == "campaign" { return await sdk.getContentByCampaignIdWithDetails("campaign", self.page) == nil }
                return await sdk.getContentByGroupSelector(groupSelector: "group", pageContext: self.page) == nil
            }
            let posts = await server.waitFor(1)
            XCTAssertEqual(posts.count, 1)
            sdk.setUser(userId: "replacement", sessionId: "replacement-session")
            server.releaseHeldResponses()
            let discarded = await task.value
            XCTAssertTrue(discarded, route)
        }
    }

    func testContextIsMixedBeforeDedupAndOnTheWire() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize(repository: repo)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let explicit = PageContext(type: .other, data: [], location: "/review", attributes: DeviceUtils.shared.contextAttributes)
        async let a = sdk.getContentBySelector(selector: "same", pageContext: page)
        async let b = sdk.getContentBySelector(selector: "same", pageContext: explicit)
        try await awaitChooseWaiters(repo, 2)
        clock.advance(10)
        _ = await (a, b)
        XCTAssertEqual(server.recorded.count, 1)
        XCTAssertEqual((server.recorded.first?.body["data"] as? [[String: Any]])?.count, 1)
        let ctx = server.recorded.first?.body["ctx"] as? [String: Any]
        XCTAssertEqual(ctx?["attributes"] as? [String: String], DeviceUtils.shared.contextAttributes)
    }

    @MainActor func testEveryPublicIdentityAPIImmediatelyInvalidatesAutomaticWaiter() async throws {
        for operation in ["setUser", "restoreUserId", "resetUser"] {
            let clock = BatchClock()
            let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize(repository: repo)
            let server = try RecordingServer()
            try await server.start()
            defer { server.stop() }
            server.reset(campaigns: [["campaignId": "automatic"]])
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            let host = UIViewController()
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = host; window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            let task = try XCTUnwrap(sdk.trackViewTask(pageContext: page, viewController: host))
            try await awaitChooseWaiters(repo, 1)
            switch operation {
            case "setUser": sdk.setUser(userId: "replacement", sessionId: "session")
            case "restoreUserId": try await sdk.restoreUserId("restored")
            default: try await sdk.resetUser()
            }
            let completed = expectation(description: "\(operation) removes waiter before clock advances")
            let completion = Task { await task.value; completed.fulfill() }
            await fulfillment(of: [completed], timeout: 1)
            clock.advance(10)
            await completion.value
            XCTAssertEqual(server.recorded.map(\.path), ["/visit"])
        }
    }

    func testRealSwiftTaskCancellationOnlyRemovesItsSharedPublicWaiter() async throws {
        for dispatched in [false, true] {
            let clock = BatchClock()
            let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize(repository: repo)
            let server = try RecordingServer()
            try await server.start()
            defer { server.releaseHeldResponses(); server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            let first = Task { await sdk.getContentBySelector(selector: "shared", pageContext: self.page) }
            let second = Task { await sdk.getContentBySelector(selector: "shared", pageContext: self.page) }
            try await awaitChooseWaiters(repo, 2)
            if dispatched {
                server.holdNextResponse(); clock.advance(10)
                _ = await server.waitFor(1)
            }
            first.cancel()
            let cancelled = expectation(description: "real task completes while peer is held")
            let completion = Task { let value = await first.value; XCTAssertNil(value); cancelled.fulfill() }
            await fulfillment(of: [cancelled], timeout: 1)
            if !dispatched { clock.advance(10) }
            server.releaseHeldResponses()
            await completion.value
            let active = await second.value
            XCTAssertNotNil(active)
            XCTAssertEqual(server.recorded.count, 1)
        }
    }

    func testOldRawCallParkedOnLeaseCannotSendAfterReplacement() async throws {
        for group in [false, true] {
            let repo = GravityRepository(urlSession: .shared)
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize(repository: repo)
            try await sdk.resetUser()
            let server = try RecordingServer()
            try await server.start()
            defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            let owner = try await repo.sessionManager.beginRequest(customUser: nil, generation: repo.sessionManager.generation)
            let task = Task {
                if group { return await sdk.getContentByGroupSelector(groupSelector: "parked", pageContext: self.page) }
                return await sdk.getContentBySelectorWithDetails(selector: "parked", pageContext: self.page)?.data
            }
            let deadline = Date().addingTimeInterval(3)
            while repo.sessionManager.parkedRequestCount != 1, Date() < deadline { await Task.yield() }
            XCTAssertEqual(repo.sessionManager.parkedRequestCount, 1)
            let nextFixture = TemporarySDKFixture(apiKey: "new", section: "new")
            _ = nextFixture.initialize(repository: repo)
            repo.sessionManager.finish(owner)
            let result = await task.value
            XCTAssertNil(result)
            XCTAssertTrue(server.recorded.isEmpty)
        }
    }

    func testLastWaiterCancellationAtAdoptionHandoffCannotSaveIdentity() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let repo = GravityRepository(urlSession: .shared)
        try repo.sessionManager.resetUser()
        let snapshot = repo.sessionManager.snapshot(customUser: nil)
        let request = ChooseBatchRequest(item: .init(selector: "last", campaignId: nil, option: ContentSettings(), rules: nil),
            envelope: .init(configuration: repo.configuration(for: sdk), ctx: page, options: Options(), user: snapshot.user, isSessionUser: true),
            snapshot: snapshot, customUser: nil, device: Device(userAgent: "fixture", id: nil, permission: nil, tracking: nil))
        var cancelledAtHandoff = false
        _ = try await repo.executeChooseBatch([.init(input: request, isActive: { true }, ifActive: { _ in
            // The cancellation wins after the optimistic active check but before
            // the batcher's serialized adoption closure can acquire ownership.
            cancelledAtHandoff = true
        })])
        XCTAssertTrue(cancelledAtHandoff)
        XCTAssertNil(repo.sessionManager.cachedUser(customUser: nil).uid)
        XCTAssertNil(repo.sessionManager.cachedUser(customUser: nil).ses)
    }

    func testChooseFirstDispatchedAfterSetUserCannotAdoptOldAnonymousSnapshot() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize(repository: repo)
        try await sdk.resetUser()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let task = Task { await sdk.getContentBySelector(selector: "old", pageContext: self.page) }
        try await awaitChooseWaiters(repo, 1)
        sdk.setUser(userId: "custom", sessionId: "custom-session")
        clock.advance(10)
        let result = await task.value
        XCTAssertNil(result)
        let uid = await sdk.getUserId()
        XCTAssertNil(uid)
        XCTAssertEqual(server.recorded.count, 1)
        XCTAssertTrue((server.recorded.first?.body["user"] as? [String: String])?.isEmpty == true)
    }

    @MainActor func testMountedUIKitAndSwiftUIPlacementsMergeInOneWindow() async throws {
        for swiftUI in [false, true] {
            let clock = BatchClock()
            let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize(repository: repo)
            let server = try RecordingServer()
            try await server.start()
            defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            let host: UIViewController
            if swiftUI {
                host = UIHostingController(rootView: VStack {
                    GravityInlineSwiftUIView(selector: "first", pageContext: page).frame(height: 100)
                    GravityInlineSwiftUIView(selector: "second", pageContext: page).frame(height: 100)
                })
            } else {
                host = UIViewController()
                for (index, selector) in ["first", "second"].enumerated() {
                    let inline = GravityInlineView(selector: selector)
                    inline.initialize(pageContext: page)
                    inline.frame = CGRect(x: 0, y: index * 120, width: 300, height: 100)
                    host.view.addSubview(inline)
                }
            }
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = host; window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            try await awaitChooseWaiters(repo, 2)
            clock.advance(10)
            let posts = await server.waitFor(1)
            XCTAssertEqual(posts.count, 1)
            let items = posts.first?.body["data"] as? [[String: Any]]
            XCTAssertEqual(Set(items?.compactMap { $0["selector"] as? String } ?? []), Set(["first", "second"]))
        }
    }

    func testColdWaveZeroIsFirstAndReleasesGateBeforeLaterWaveCompletes() async throws {
        for _ in 0..<32 {
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize()
            let server = try RecordingServer()
            try await server.start()
            defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            let repo = GravityRepository(urlSession: .shared)
            try repo.sessionManager.resetUser()
            let firstGate = DispatchGroup(); firstGate.enter()
            let secondGate = DispatchGroup(); secondGate.enter()
            let secondStarted = expectation(description: "second wave")
            server.setResponseHandler { request in
                let item = (request.body["data"] as? [[String: Any]])?.first ?? [:]
                let option = item["option"] as? [String: Any] ?? [:]
                let second = option["skusOnly"] as? Bool == true
                if second { secondStarted.fulfill() }
                return .init(json: ["user": ["uid": "assigned", "ses": "assigned-session"], "data": []],
                             sendAfter: item["group"] != nil ? nil : (second ? secondGate : firstGate))
            }
            let snapshot = repo.sessionManager.snapshot(customUser: nil)
            let requests = (0..<2).map { index in
                ChooseBatchRequest(item: .init(selector: "same", campaignId: nil, option: ContentSettings(skusOnly: index == 1), rules: nil),
                    envelope: .init(configuration: repo.configuration(for: sdk), ctx: page, options: Options(), user: snapshot.user, isSessionUser: true),
                    snapshot: snapshot, customUser: nil, device: Device(userAgent: "fixture", id: nil, permission: nil, tracking: nil))
            }
            let task = Task { try await repo.executeChooseBatch(requests.map { .init(input: $0, isActive: { true }, ifActive: { $0() }) }) }
            let first = await server.waitFor(1)
            let item = (first.first?.body["data"] as? [[String: Any]])?.first
            let firstIsZero = (item?["option"] as? [String: Any])?["skusOnly"] as? Bool == false
            XCTAssertTrue(firstIsZero, "wave zero must acquire cold ownership first")
            firstGate.leave()
            await fulfillment(of: [secondStarted], timeout: 2)
            if firstIsZero {
                XCTAssertEqual(repo.sessionManager.cachedUser(customUser: nil).ses, "assigned-session")
                let probeDone = expectation(description: "session gate free while second response is held")
                let probe = Task {
                    let response = await repo.chooseByGroupWithDetails(group: "probe", options: Options(), contentSettings: ContentSettings(), pageContext: self.page)
                    XCTAssertNotNil(response); probeDone.fulfill()
                }
                await fulfillment(of: [probeDone], timeout: 2)
                secondGate.leave()
                await probe.value
            } else { secondGate.leave() }
            _ = try await task.value
            let secondUser = server.recorded.first { request in
                let item = (request.body["data"] as? [[String: Any]])?.first
                return (item?["option"] as? [String: Any])?["skusOnly"] as? Bool == true
            }?.body["user"] as? [String: String]
            XCTAssertEqual(secondUser?["ses"], "assigned-session")
        }
    }

    func testInFlightRawGroupAndDetailsRetainUIDAcrossSetUser() async throws {
        for group in [false, true] {
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize()
            try await sdk.resetUser()
            let server = try RecordingServer()
            try await server.start()
            defer { server.releaseHeldResponses(); server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            server.holdNextResponse()
            let task = Task {
                if group { return await sdk.getContentByGroupSelector(groupSelector: "inflight", pageContext: self.page) }
                return await sdk.getContentBySelectorWithDetails(selector: "inflight", pageContext: self.page)?.data
            }
            _ = await server.waitFor(1)
            sdk.setUser(userId: "custom", sessionId: "custom-session")
            server.releaseHeldResponses()
            let result = await task.value
            XCTAssertNil(result)
            let uid = await sdk.getUserId()
            XCTAssertEqual(uid, "server-uid")
        }
    }

    func testPresentationIsRevalidatedAtFlushWithoutExplicitPendingRemoval() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize(repository: repo)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let generation = repo.sessionManager.generation
        let task = Task { await repo.chooseByCampaignId(campaignId: "auto", options: Options(), contentSettings: ContentSettings(),
            pageContext: self.page, identityGeneration: generation, presentation: true) }
        try await awaitChooseWaiters(repo, 1)
        repo.sessionManager.invalidate()
        clock.advance(10)
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertTrue(server.recorded.isEmpty)
    }

}
