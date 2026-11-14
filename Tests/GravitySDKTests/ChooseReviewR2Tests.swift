import XCTest
@testable import GravitySDK

final class ChooseReviewR2Tests: XCTestCase {
    private var savedUID: String?
    override func setUp() { super.setUp(); savedUID = UserDefaults.standard.string(forKey: "gravity_user_id") }
    override func tearDown() { UserDefaults.standard.set(savedUID, forKey: "gravity_user_id"); super.tearDown() }
    private let page = PageContext(type: .other, data: [], location: "/r2")

    func testResetAndRestoreInvalidateAfterGenerationChangeEvenWhenStorageThrows() async throws {
        for restore in [false, true] {
            for failing in [false, true] {
                let clock = BatchClock()
                let storage = ObservedIdentityStorage()
                let manager = SessionManager(storage: storage)
                let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule, sessionManager: manager)
                let fixture = TemporarySDKFixture()
                let sdk = fixture.initialize(repository: repo)
                let pendingAtMutation = BatchRecord<Int>()
                storage.mutation = { pendingAtMutation.append(repo.pendingChooseWaiterCount) }
                defer { storage.mutation = nil }
                storage.failing = failing
                let task = Task { await repo.chooseBySelector(selector: "automatic", options: Options(), contentSettings: ContentSettings(),
                    pageContext: self.page, presentation: true) }
                try await awaitChooseWaiters(repo, 1)
                let generation = manager.generation
                do {
                    if restore { try await sdk.restoreUserId("replacement") }
                    else { try await sdk.resetUser() }
                    XCTAssertFalse(failing)
                } catch {
                    XCTAssertTrue(failing)
                    XCTAssertEqual(error as? GravityUserIdError, restore ? .storageWriteFailed : .storageRemovalFailed)
                }
                // Storage mutation happens after invalidateLocked bumps the
                // generation. Pending invalidation must follow it, even on error.
                XCTAssertEqual(pendingAtMutation.values, [1])
                XCTAssertGreaterThan(manager.generation, generation)
                XCTAssertEqual(repo.pendingChooseWaiterCount, 0)
                XCTAssertTrue(clock.deadlines.isEmpty)
                let completed = expectation(description: "throwing identity mutation releases waiter")
                let completion = Task { let result = await task.value; XCTAssertNil(result); completed.fulfill() }
                await fulfillment(of: [completed], timeout: 1)
                task.cancel()
                await completion.value
            }
        }
    }

    func testInvalidatedChooseWaitersEmitNoErrorLogs() async throws {
        for kind in ["automatic", "anchor-primitive", "shared", "public", "replacement"] {
            let clock = BatchClock()
            let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
            let fixture = TemporarySDKFixture()
            let server = try RecordingServer()
            try await server.start()
            defer { server.stop() }
            let errors = BatchRecord<String>()
            let listener: GravityLogListener = { level, message in if level == .error { errors.append(message) } }
            let sdk = fixture.initialize(repository: repo, proxyUrl: server.url, logListener: listener)
            defer { GravitySDK.instance.setLogListener(nil) }
            let independent = kind == "public" || kind == "replacement"
            let first = Task {
                if independent { return await sdk.getContentBySelector(selector: "same", pageContext: self.page) }
                return await repo.chooseBySelector(selector: "same", options: Options(), contentSettings: ContentSettings(),
                    pageContext: self.page, presentation: true)
            }
            var peer: Task<ContentResponse?, Never>?
            if kind == "shared" {
                peer = Task { await sdk.getContentBySelector(selector: "same", pageContext: self.page) }
            }
            try await awaitChooseWaiters(repo, kind == "shared" ? 2 : 1)
            let replacement = TemporarySDKFixture()
            if kind == "replacement" {
                _ = replacement.initialize(repository: repo, proxyUrl: server.url, logListener: listener)
            } else { try await sdk.resetUser() }
            if kind == "public" || kind == "shared" {
                server.setResponseHandler { _ in .init(json: ["user": ["uid": "stale"], "data": []], status: 500) }
                clock.advance(10)
            }
            let completed = expectation(description: "invalidated waiter finishes silently")
            let completion = Task { let result = await first.value; XCTAssertNil(result); completed.fulfill() }
            await fulfillment(of: [completed], timeout: 1)
            first.cancel()
            await completion.value
            if let peer { let result = await peer.value; XCTAssertNil(result) }
            XCTAssertTrue(errors.values.isEmpty, "\(kind): \(errors.values)")
        }
    }

    /// A visit parked behind the cold session stays parked across a repeated initialize and is
    /// sent with the session that request opens: one device uid, no extra anonymous session.
    func testReinitializeKeepsParkedVisitBehindTheColdSessionOwner() async throws {
        final class Counter: @unchecked Sendable { var value = 0 }
        let repo = GravityRepository(urlSession: .shared)
        let oldFixture = TemporarySDKFixture(apiKey: "old-key", section: "old-sec")
        let nextFixture = TemporarySDKFixture(apiKey: "new-key", section: "new-sec")
        let server = try RecordingServer()
        try await server.start()
        defer { server.releaseHeldResponses(); server.stop() }
        let answers = Counter()
        server.setResponseHandler { request in
            answers.value += 1
            // The first answer opens the session; a request sent with it gets it back. A request
            // sent without a session would be given another device uid.
            let sentSession = (request.body["user"] as? [String: Any])?["ses"] as? String
            let user = answers.value == 1 || sentSession == "first-ses"
                ? ["uid": "first-uid", "ses": "first-ses"] : ["uid": "second-uid", "ses": "second-ses"]
            return .init(json: ["user": user, "campaigns": [], "data": []])
        }
        let old = oldFixture.initialize(repository: repo, proxyUrl: server.url)
        await old.offlineEventQueue.stop()
        try await old.resetUser()
        server.holdNextResponse()
        let opening = Task { await old.getContentBySelectorWithDetails(selector: "a", pageContext: page) }
        _ = await server.waitFor(1)
        let visit = try XCTUnwrap(old.trackViewTask(pageContext: page))
        let deadline = Date().addingTimeInterval(3)
        while repo.sessionManager.parkedRequestCount != 1, Date() < deadline { await Task.yield() }
        XCTAssertEqual(repo.sessionManager.parkedRequestCount, 1)

        let next = nextFixture.initialize(repository: repo, proxyUrl: server.url)
        await next.offlineEventQueue.stop()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(server.recorded.count, 1, "The parked visit waits for the session being opened")

        server.releaseHeldResponses()
        _ = await opening.value
        await visit.value
        let visitBody = try XCTUnwrap(server.recorded.first { $0.path.hasSuffix("/visit") }?.body)
        XCTAssertEqual((visitBody["user"] as? [String: Any])?["ses"] as? String, "first-ses")
        let uid = await next.getUserId()
        XCTAssertEqual(uid, "first-uid")
    }

    func testOldParkedVisitStaysBehindTheInitializerAcrossReinitialize() async throws {
        let repo = GravityRepository(urlSession: .shared)
        let oldFixture = TemporarySDKFixture(apiKey: "old-key", section: "old-sec")
        let nextFixture = TemporarySDKFixture(apiKey: "new-key", section: "new-sec")
        let server = try RecordingServer()
        try await server.start()
        defer { server.releaseHeldResponses(); server.stop() }
        let old = oldFixture.initialize(repository: repo, proxyUrl: server.url)
        try await old.resetUser()
        let owner = try await repo.sessionManager.beginRequest(customUser: nil, generation: repo.sessionManager.generation)
        server.holdNextResponse()
        let visit = try XCTUnwrap(old.trackViewTask(pageContext: page))
        let deadline = Date().addingTimeInterval(3)
        while repo.sessionManager.parkedRequestCount != 1, Date() < deadline { await Task.yield() }
        XCTAssertEqual(repo.sessionManager.parkedRequestCount, 1)
        // Configured before installation so the parked visit stays local. Its
        // known credential-attribution defect is deliberately not changed here.
        let next = nextFixture.initialize(repository: repo, proxyUrl: server.url)
        let early = await server.waitFor(1, timeout: 0.5)
        XCTAssertEqual(early.count, 0, "Reinitialization keeps the old visit behind the session being opened")
        // The initializer ends without a session: the visit opens it, as in 1.4.0.
        repo.sessionManager.finish(owner)
        let posts = await server.waitFor(1, timeout: 2)
        XCTAssertEqual(posts.count, 1)
        server.releaseHeldResponses()
        await visit.value
        let uid = await next.getUserId()
        XCTAssertEqual(uid, "server-uid")
    }

    func testReplacementRequestSharesTheDispatchedColdSession() async throws {
        let repo = GravityRepository(urlSession: .shared)
        let oldFixture = TemporarySDKFixture(apiKey: "old-key", section: "old-sec")
        let nextFixture = TemporarySDKFixture(apiKey: "new-key", section: "new-sec")
        let server = try RecordingServer()
        try await server.start()
        defer { server.releaseHeldResponses(); server.stop() }
        let old = oldFixture.initialize(repository: repo, proxyUrl: server.url)
        try await old.resetUser()
        server.holdNextResponse()
        let first = Task { await old.getContentByGroupSelector(groupSelector: "old", pageContext: self.page) }
        _ = await server.waitFor(1)
        let next = nextFixture.initialize(repository: repo, proxyUrl: server.url)
        let second = Task { await next.getContentByGroupSelector(groupSelector: "new", pageContext: self.page) }
        // The replacement must reuse the device session from the POST already
        // on the wire rather than issue another UID-less initialization.
        await Task.yield()
        XCTAssertEqual(server.recorded.count, 1)
        server.releaseHeldResponses()
        _ = await (first.value, second.value)
        let posts = server.recorded
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual((posts.last?.body["user"] as? [String: Any])?["uid"] as? String, "server-uid")
    }
}

private final class ObservedIdentityStorage: UserIdStorage {
    var mutation: (() -> Void)?
    var failing = false
    func getUserId() -> String? { "original" }
    func setUserId(_ uid: String) throws {
        mutation?()
        if failing { throw GravityUserIdError.storageWriteFailed }
    }
    func removeUserId() throws {
        mutation?()
        if failing { throw GravityUserIdError.storageRemovalFailed }
    }
}
