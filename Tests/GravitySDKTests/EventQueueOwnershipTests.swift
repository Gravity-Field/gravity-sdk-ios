import XCTest
@testable import GravitySDK

/// Which queue an event belongs to: the queue of the SDK instance that raised it, checked
/// against that queue's own generation, and no queue at all for the SDK before `initialize`.
final class EventQueueOwnershipTests: XCTestCase {
    private let page = PageContext(type: .other, data: [], location: "/ownership")

    override func tearDown() {
        EventQueueRegistry.rootOverrideForTests = nil
        super.tearDown()
    }

    /// After a `clearQueue` the old instance's queue is in a later generation than a fresh
    /// queue. An event the old instance raised just before `initialize` with another key is
    /// compared with its own queue, not the new one: it goes online or stays queued.
    func testOldInstanceEventRaisedBeforeReinitializeAfterClearIsNotLost() async throws {
        let first = TemporarySDKFixture(apiKey: "generation-a", section: "generation-a")
        let sdk = first.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: ["campaigns": []]) }
        sdk.setUser(userId: "generation-user", sessionId: "generation-session")
        EventQueueRegistry.rootOverrideForTests = first.root
        try await sdk.clearQueue()
        let oldQueue = sdk.offlineEventQueue
        // What `triggerEvent` captures when the event is raised, before its task runs.
        let submission = sdk.eventSubmission()
        XCTAssertTrue(submission.queue === oldQueue)
        let second = TemporarySDKFixture(apiKey: "generation-b", section: "generation-b")
        let next = second.initialize()
        defer { next.setOptions(options: nil, contentSettings: nil, proxyUrl: nil) }
        XCTAssertNotEqual(next.offlineEventQueue.generationToken(), oldQueue.generationToken(),
                          "control: the new queue is in another generation")
        _ = await GravityRepository.instance.event(events: [CustomEvent(type: "generation", name: "generation")],
            raisedAt: Date(), pageContext: page, options: Options(), customerUser: sdk.user, submission: submission)
        let sent = server.recorded.filter { $0.path == "/event" }
        let pending = await oldQueue.pendingCount()
        XCTAssertEqual(sent.count + pending, 1, "the event went online or into the old instance's queue")
        if let body = sent.first?.body {
            XCTAssertEqual(body["sec"] as? String, "generation-a", "sent in the namespace it was raised for")
        }
        await oldQueue.stop()
        await next.offlineEventQueue.stop()
    }

    /// A reference to the SDK kept from before `initialize` (the placeholder `instance` returned
    /// then), used after `initialize`: `setOptions`, `setUser`, `resetUser` and `restoreUserId`
    /// open no queue, and the identity changes still end the lifetime the open queues share.
    func testStalePlaceholderReferenceAfterInitializeOpensNoQueueAndEndsTheSharedLifetime() async throws {
        let fixture = TemporarySDKFixture(apiKey: "stale-placeholder", section: "stale-placeholder")
        let current = fixture.initialize()
        defer { Task { await current.offlineEventQueue.stop() } }
        let saved = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(saved, forKey: "gravity_user_id") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        EventQueueRegistry.rootOverrideForTests = root
        let open = EventQueueRegistry.queue(apiKey: "uninitialized-live", section: "s")
        let liveBefore = EventQueueRegistry.liveFileURLs()
        let start = open.identityLifetime.snapshot().processToken
        let stub = GravitySDK.makeUninitializedPlaceholder()
        stub.setOptions(options: nil, contentSettings: nil, proxyUrl: "http://127.0.0.1:9")
        defer { stub.setOptions(options: nil, contentSettings: nil, proxyUrl: nil) }
        stub.setUser(userId: "stub-user", sessionId: "stub-session")
        let afterSetUser = open.identityLifetime.snapshot().processToken
        XCTAssertNotEqual(afterSetUser, start, "setUser ends the shared lifetime in memory")
        try await stub.resetUser()
        let afterReset = open.identityLifetime.snapshot().processToken
        XCTAssertNotEqual(afterReset, afterSetUser, "resetUser ends the shared lifetime")
        try await stub.restoreUserId("stub-restored")
        XCTAssertNotEqual(open.identityLifetime.snapshot().processToken, afterReset, "restoreUserId ends it too")
        XCTAssertFalse(stub.hasOfflineEventQueueForTests, "no queue for the SDK before initialize")
        XCTAssertTrue(EventQueueRegistry.liveFileURLs().isSubset(of: liveBefore), "no queue file was opened")
        await open.stop()
    }

    /// An event raised through a reference kept from before `initialize` goes with the current
    /// instance's queue, API key and section, as in 1.3.1; the placeholder opens no queue.
    func testStalePlaceholderReferenceSendsEventsWithTheCurrentInstance() async throws {
        let fixture = TemporarySDKFixture(apiKey: "current-key", section: "current-section")
        let current = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        current.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        defer { current.setOptions(options: nil, contentSettings: nil, proxyUrl: nil) }
        server.setResponseHandler { _ in .init(json: ["campaigns": []]) }
        current.setUser(userId: "stale-user", sessionId: "stale-session")
        let stub = GravitySDK.makeUninitializedPlaceholder()
        let submission = stub.eventSubmission()
        XCTAssertTrue(submission.queue === current.offlineEventQueue)
        XCTAssertEqual(submission.apiKey, "current-key")
        XCTAssertEqual(submission.section, "current-section")
        await stub.triggerEventTask(events: [CustomEvent(type: "stale", name: "stale")], pageContext: page)?.value
        let event = try XCTUnwrap(server.recorded.first { $0.path == "/event" })
        XCTAssertEqual(event.body["sec"] as? String, "current-section")
        XCTAssertFalse(stub.hasOfflineEventQueueForTests, "the placeholder opens no queue")
        await current.offlineEventQueue.stop()
    }
}
