import XCTest
import UIKit
@testable import GravitySDK

final class ChooseBatchingTests: XCTestCase {
    private var savedUID: String?
    override func setUp() { super.setUp(); savedUID = UserDefaults.standard.string(forKey: "gravity_user_id") }
    override func tearDown() { UserDefaults.standard.set(savedUID, forKey: "gravity_user_id"); super.tearDown() }

    @MainActor func testConcurrentPublicNonDetailsMergeButDetailsRemainIndependent() async throws {
        let fixture = TemporarySDKFixture()
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let sdk = fixture.initialize(repository: repo)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let page = PageContext(type: .other, data: [], location: "/batch")
        async let first = sdk.getContentBySelector(selector: "hero", pageContext: page)
        async let second = sdk.getContentByCampaignId("007", page)
        try await awaitChooseWaiters(repo, 2)
        clock.advance(10)
        _ = await (first, second)
        let posts = server.recorded.filter { $0.path == "/choose" }
        XCTAssertEqual(posts.count, 1, "A-002/A-008: non-details requests must merge")
        XCTAssertEqual((posts.first?.body["data"] as? [[String: Any]])?.count, 2)
        server.reset()
        async let details = sdk.getContentBySelectorWithDetails(selector: "hero", pageContext: page)
        async let ordinary = sdk.getContentBySelector(selector: "hero", pageContext: page)
        try await awaitChooseWaiters(repo, 1)
        clock.advance(10)
        _ = await (details, ordinary)
        XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 2)
    }
    func testCancelledColdInitializerWaveReleasesOwnershipForSiblingWave() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.releaseHeldResponses(); server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let repo = GravityRepository(urlSession: .shared)
        try repo.sessionManager.resetUser()
        let snapshot = repo.sessionManager.snapshot(customUser: nil)
        let envelope = ChooseBatchRequest.EnvelopeKey(configuration: repo.configuration(for: sdk),
            ctx: PageContext(type: .other, data: [], location: "/cancel-wave"), options: Options(), user: snapshot.user, isSessionUser: true)
        let clock = BatchClock()
        let batcher = PendingChooseBatcher<ChooseBatchRequest, ContentResponse>(schedule: clock.schedule, execute: repo.executeChooseBatch)
        let firstID = UUID()
        let secondDone = expectation(description: "sibling elects after cancelled initializer")
        let cancelledDone = expectation(description: "cancelled waiter")
        for index in 0..<2 {
            let input = ChooseBatchRequest(item: .init(selector: "same", campaignId: nil,
                option: ContentSettings(skusOnly: index == 1), rules: nil), envelope: envelope,
                snapshot: snapshot, customUser: nil, device: Device(userAgent: "fixture", id: nil, permission: nil, tracking: nil))
            batcher.enqueue(id: index == 0 ? firstID : UUID(), input: input, key: try input.dedupKey,
                            group: try input.groupKey, presentation: false) { result in
                if index == 0 {
                    if case .success = result { XCTFail("cancelled initializer delivered") }
                    cancelledDone.fulfill()
                } else {
                    XCTAssertNotNil(try? result.get())
                    secondDone.fulfill()
                }
            }
        }
        server.holdNextResponse()
        clock.advance(10)
        _ = await server.waitFor(1)
        batcher.cancel(firstID)
        await fulfillment(of: [cancelledDone, secondDone], timeout: 2)
        server.releaseHeldResponses()
        XCTAssertEqual(server.recorded.count, 2)
        XCTAssertEqual(repo.sessionManager.cachedUser(customUser: nil).uid, "server-uid")
    }

    func testLatestCapturedEpochOwnsEveryWaveInCompatibleAnonymousGroup() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let repo = GravityRepository(urlSession: .shared)
        try repo.sessionManager.resetUser()
        var requests = [ChooseBatchRequest]()
        for index in 0..<2 {
            if index == 1 { repo.sessionManager.invalidate() }
            let snapshot = repo.sessionManager.snapshot(customUser: nil)
            requests.append(.init(item: .init(selector: "same", campaignId: nil, option: ContentSettings(skusOnly: index == 1), rules: nil),
                envelope: .init(configuration: repo.configuration(for: sdk), ctx: PageContext(type: .other, data: [], location: "/mixed-epoch"),
                    options: Options(), user: snapshot.user, isSessionUser: true), snapshot: snapshot, customUser: nil,
                device: Device(userAgent: "fixture", id: nil, permission: nil, tracking: nil)))
        }
        _ = try await repo.executeChooseBatch(requests.map { .init(input: $0, isActive: { true }, ifActive: { $0() }) })
        XCTAssertEqual(server.recorded.count, 2)
        XCTAssertEqual((server.recorded.last?.body["user"] as? [String: String])?["uid"], "server-uid")
        XCTAssertEqual((server.recorded.last?.body["user"] as? [String: String])?["ses"], "server-ses")
    }

    func testReplacingSDKClearsOldWindowAndFreezesCredentials() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let oldFixture = TemporarySDKFixture(apiKey: "old-key", section: "old-sec")
        let newFixture = TemporarySDKFixture(apiKey: "new-key", section: "new-sec")
        let old = oldFixture.initialize(repository: repo)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        old.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let scheduled = expectation(description: "old pending")
        clock.onSchedule = { scheduled.fulfill() }
        let page = PageContext(type: .other, data: [], location: "/replacement")
        let oldTask = Task { await old.getContentBySelector(selector: "old", pageContext: page) }
        await fulfillment(of: [scheduled], timeout: 2)
        let next = newFixture.initialize(repository: repo)
        let oldResult = await oldTask.value
        XCTAssertNil(oldResult)
        clock.advance(10)
        XCTAssertTrue(server.recorded.isEmpty)
        next.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let fresh = expectation(description: "fresh pending")
        clock.onSchedule = { fresh.fulfill() }
        let task = Task { await next.getContentBySelector(selector: "new", pageContext: page) }
        await fulfillment(of: [fresh], timeout: 2)
        clock.advance(10)
        let result = await task.value
        XCTAssertNotNil(result)
        XCTAssertEqual(server.recorded.count, 1)
        XCTAssertEqual(server.recorded.first?.body["sec"] as? String, "new-sec")
        XCTAssertEqual(server.recorded.first?.headers["authorization"], "Bearer new-key")
    }

    func testPublicResetKeepsIndependentPendingPOSTUnderCapturedUser() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize(repository: repo)
        try await sdk.restoreUserId("captured-old")
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let scheduled = expectation(description: "public pending")
        clock.onSchedule = { scheduled.fulfill() }
        let task = Task { await sdk.getContentBySelector(selector: "independent", pageContext: PageContext(type: .other, data: [], location: "")) }
        await fulfillment(of: [scheduled], timeout: 2)
        try await sdk.resetUser()
        clock.advance(10)
        let result = await task.value
        XCTAssertNil(result)
        XCTAssertEqual(server.recorded.count, 1)
        XCTAssertEqual((server.recorded.first?.body["user"] as? [String: String])?["uid"], "captured-old")
        let uid = await sdk.getUserId()
        XCTAssertNil(uid)
    }

    @MainActor func testPublicResetRemovesPendingAutomaticPresentationBeforePOST() async throws {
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
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let scheduled = expectation(description: "automatic pending")
        clock.onSchedule = { scheduled.fulfill() }
        let task = try XCTUnwrap(sdk.trackViewTask(pageContext: PageContext(type: .other, data: [], location: "/automatic"), viewController: host))
        await fulfillment(of: [scheduled], timeout: 2)
        try await sdk.resetUser()
        await task.value
        clock.advance(10)
        XCTAssertEqual(server.recorded.map(\.path), ["/visit"])
        XCTAssertNil(host.presentedViewController)
    }

    func testWarmDuplicateIdentifierWavesCanOverlap() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let repo = GravityRepository(urlSession: .shared)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let lease = try await repo.sessionManager.beginRequest(customUser: nil, generation: repo.sessionManager.generation)
        try repo.sessionManager.accept(User(uid: "warm", ses: "warm-session"), for: lease)
        repo.sessionManager.finish(lease)
        let bothStarted = expectation(description: "both warm waves before either response")
        bothStarted.expectedFulfillmentCount = 2
        let release = DispatchGroup()
        release.enter()
        server.observeRequests { _ in bothStarted.fulfill() }
        server.setResponseHandler { _ in .init(json: ["user": ["uid": "warm", "ses": "warm-session"], "data": []], sendAfter: release) }
        let snapshot = repo.sessionManager.snapshot(customUser: nil)
        let requests = (0..<2).map { index in
            ChooseBatchRequest(item: .init(selector: "same", campaignId: nil, option: ContentSettings(skusOnly: index == 1), rules: nil),
                envelope: .init(configuration: repo.configuration(for: sdk), ctx: PageContext(type: .other, data: [], location: ""),
                                options: Options(), user: snapshot.user, isSessionUser: true),
                snapshot: snapshot, customUser: nil, device: Device(userAgent: "fixture", id: nil, permission: nil, tracking: nil))
        }
        let task = Task { try await repo.executeChooseBatch(requests.map { .init(input: $0, isActive: { true }, ifActive: { $0() }) }) }
        await fulfillment(of: [bothStarted], timeout: 2)
        XCTAssertEqual(server.recorded.count, 2)
        release.leave()
        let responses = try await task.value
        XCTAssertEqual(responses.count, 2)
    }

    func testExplicitUserWithOnlyUIDNeverAdoptsIntoDeviceSession() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let repo = GravityRepository(urlSession: .shared)
        try repo.sessionManager.resetUser()
        let explicit = User(uid: "custom-owned", ses: "custom-session", attributes: ["role": "custom"])
        let page = PageContext(type: .other, data: [], location: "/custom")
        _ = await repo.chooseBySelector(selector: "a", options: Options(), contentSettings: ContentSettings(), customerUser: explicit, pageContext: page)
        _ = await repo.chooseByCampaignIdWithDetails(campaignId: "c", options: Options(), contentSettings: ContentSettings(), customerUser: explicit, pageContext: page)
        XCTAssertEqual(server.recorded.count, 2)
        for request in server.recorded {
            let user = request.body["user"] as? [String: Any]
            XCTAssertEqual(user?["uid"] as? String, "custom-owned")
            XCTAssertEqual(user?["ses"] as? String, "custom-session")
        }
        XCTAssertNil(repo.sessionManager.cachedUser(customUser: nil).uid)
        XCTAssertNil(repo.sessionManager.cachedUser(customUser: nil).ses)
    }

    func testParseFailureGroupDoesNotPreventOtherColdGroupFromElecting() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { request in
            let selector = (request.body["data"] as? [[String: Any]])?.first?["selector"] as? String
            return .init(json: ["user": ["uid": "fresh", "ses": "fresh-session"], "data": []],
                         rawBody: selector == "bad" ? Data("not-json".utf8) : nil)
        }
        let repo = GravityRepository(urlSession: .shared)
        try repo.sessionManager.resetUser()
        let clock = BatchClock()
        let batcher = PendingChooseBatcher<ChooseBatchRequest, ContentResponse>(schedule: clock.schedule, execute: repo.executeChooseBatch)
        let done = expectation(description: "unrelated envelopes settle")
        done.expectedFulfillmentCount = 2
        let snapshot = repo.sessionManager.snapshot(customUser: nil)
        for name in ["bad", "good"] {
            let request = ChooseBatchRequest(item: .init(selector: name, campaignId: nil, option: ContentSettings(), rules: nil),
                envelope: .init(configuration: repo.configuration(for: sdk), ctx: PageContext(type: .other, data: [], location: name),
                                options: Options(), user: snapshot.user, isSessionUser: true), snapshot: snapshot, customUser: nil,
                device: Device(userAgent: "fixture", id: nil, permission: nil, tracking: nil))
            batcher.enqueue(id: UUID(), input: request, key: try request.dedupKey, group: try request.groupKey, presentation: false) { result in
                if name == "bad" { if case .success = result { XCTFail("invalid JSON succeeded") } }
                else { XCTAssertEqual((try? result.get())?.user?.uid, "fresh") }
                done.fulfill()
            }
        }
        clock.advance(10)
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(server.recorded.count, 2)
        XCTAssertEqual(repo.sessionManager.cachedUser(customUser: nil).uid, "fresh")
    }

    func testNoShowStaysIndependentOfPendingPresentationOnSuccessResetCancelAndFailure() async throws {
        for outcome in ["success", "reset", "cancel", "failure"] {
            let clock = BatchClock()
            let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
            let fixture = TemporarySDKFixture()
            let callbacks = BatchRecord<TrackingEvent>()
            let sdk = fixture.initialize(callback: { callbacks.append($0) }, repository: repo)
            try await sdk.resetUser()
            let server = try RecordingServer()
            try await server.start()
            defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            let root: [String: Any] = ["contentId": "root", "contentType": "native", "deliveryMethod": "modal",
                "variables": ["elements": [["type": "text", "text": "fixture"]]]]
            let answer: [String: Any] = ["user": ["uid": "u", "ses": "s"], "opaque": ["kept": true],
                "data": [["payload": [["campaignId": "camp-a", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [root]]]]]]
            let hold = DispatchGroup()
            hold.enter()
            var released = false
            defer { if !released { hold.leave() } }
            let headlessStarted = expectation(description: "NoShow bypasses pending window \(outcome)")
            server.observeRequests { request in
                if (request.body["data"] as? [[String: Any]])?.first?["campaignId"] != nil { headlessStarted.fulfill() }
            }
            server.setResponseHandler { request in
                if request.path == "/visit" {
                    return .init(json: ["user": ["uid": "u", "ses": "s"], "campaigns": [["campaignId": "camp-a"]]])
                }
                let headless = (request.body["data"] as? [[String: Any]])?.first?["campaignId"] != nil
                return .init(json: answer, status: headless && outcome == "failure" ? 500 : 200,
                             sendAfter: headless ? hold : nil)
            }
            let scheduled = expectation(description: "ordinary pending \(outcome)")
            clock.onSchedule = { scheduled.fulfill() }
            let page = PageContext(type: .other, data: [], location: "/noshow-batch")
            let ordinary = Task { await sdk.getContentBySelector(selector: "presentation", pageContext: page) }
            await fulfillment(of: [scheduled], timeout: 2)
            let noShow = Task { try await sdk.trackViewNoShow(pageContext: page) }
            await fulfillment(of: [headlessStarted], timeout: 2)
            XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 1)
            if outcome == "reset" { try await sdk.resetUser() }
            if outcome == "cancel" { noShow.cancel() }
            hold.leave(); released = true
            do {
                let result = try await noShow.value
                if outcome == "success" { XCTAssertEqual(result?.json["opaque"]?["kept"], .bool(true)) }
                else if outcome == "cancel" { XCTFail("cancelled NoShow did not throw") }
                else { XCTAssertNil(result) }
            } catch { XCTAssertEqual(outcome, "cancel"); XCTAssertTrue(error is CancellationError) }
            clock.advance(10)
            let content = await ordinary.value
            if outcome == "reset" { XCTAssertNil(content) }
            else { XCTAssertNotNil(content) }
            let posts = server.recorded.filter { $0.path == "/choose" }
            XCTAssertEqual(posts.count, 2, outcome)
            XCTAssertTrue(posts.allSatisfy { ($0.body["data"] as? [[String: Any]])?.count == 1 })
            XCTAssertFalse(callbacks.values.contains { $0 is ContentImpressionEvent || $0 is ContentVisibleImpressionEvent })
        }
    }

}
