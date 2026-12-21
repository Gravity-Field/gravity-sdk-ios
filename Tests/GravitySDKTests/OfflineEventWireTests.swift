import XCTest
import UIKit
@testable import GravitySDK

final class OfflineEventWireTests: XCTestCase {
    private let page = PageContext(type: .other, data: [], location: "/queue")

    func testEventIdentityAndTimeSurviveRestartAndNeverFetchDeferredCampaigns() async throws {
        let fixture = TemporarySDKFixture(apiKey: "offline-wire", section: "offline-wire")
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "A", sessionId: "session-A")
        server.setResponseHandler { _ in .init(json: ["campaigns": [["campaignId": "stale"]]], status: 503) }
        let event = CustomEvent(type: "offline", name: "Original", customProps: ["value": "frozen"])
        let response = try await sdk.triggerEventNoShow(events: [event], pageContext: page)
        XCTAssertNil(response)
        let original = try XCTUnwrap(server.recorded.first?.body)
        let originalTime = try XCTUnwrap((original["data"] as? [[String: Any]])?.first?["eventTime"] as? String)
        XCTAssertFalse(originalTime.isEmpty)
        let pending = await sdk.pendingDeliveries()
        XCTAssertEqual(pending, 1)
        sdk.setUser(userId: "B", sessionId: "session-B")
        try await sdk.resetUser()
        await sdk.offlineEventQueue.stop()
        server.setResponseHandler { _ in .init(json: ["campaigns": [["campaignId": "stale"]], "user": ["uid": "foreign", "ses": "foreign"]]) }
        let restored = fixture.initialize()
        restored.setUser(userId: "B", sessionId: "session-B")
        restored.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        await restored.flushQueue()
        let events = server.recorded.filter { $0.path == "/event" }
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.last?.body as? NSDictionary, original as NSDictionary)
        XCTAssertEqual((events.last?.body["user"] as? [String: Any])?["custom"] as? String, "A")
        XCTAssertEqual((events.last?.body["data"] as? [[String: Any]])?.first?["eventTime"] as? String, originalTime)
        XCTAssertFalse(server.recorded.contains { $0.path == "/choose" })
        let remaining = await restored.pendingDeliveries()
        XCTAssertEqual(remaining, 0)
        await restored.offlineEventQueue.stop()
    }

    func testEventIsDurableBeforeWaitingForSessionAndClearCancelsThatWaitersSend() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let sessions = GravityRepository.instance.sessionManager
        let owner = try await sessions.beginRequest(customUser: nil, generation: sessions.generation)
        let event = Task {
            await GravityRepository.instance.event(events: [CustomEvent(type: "queued", name: "queued")], raisedAt: Date(timeIntervalSince1970: 1234),
                pageContext: page, options: Options(), customerUser: nil)
        }
        let file = fixture.root.appendingPathComponent("events.json")
        let persisted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in FileManager.default.fileExists(atPath: file.path) }, object: nil)
        await fulfillment(of: [persisted], timeout: 2)
        let pending = await sdk.pendingDeliveries()
        XCTAssertEqual(pending, 1)
        XCTAssertTrue(server.recorded.isEmpty)
        EventQueueRegistry.rootOverrideForTests = fixture.root
        defer { EventQueueRegistry.rootOverrideForTests = nil }
        try await sdk.clearQueue()
        sessions.finish(owner)
        _ = await event.value
        XCTAssertTrue(server.recorded.isEmpty)
        let remaining = await sdk.pendingDeliveries()
        XCTAssertEqual(remaining, 0)
        await sdk.offlineEventQueue.stop()
    }

    func testPreviouslySentUidlessBodyDoesNotAdoptIdentityAfterReset() async throws {
        let saved = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(saved, forKey: "gravity_user_id") }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        try await sdk.resetUser()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "anonymous", name: "anonymous")], pageContext: page)
        let original = try XCTUnwrap(server.recorded.first?.body)
        XCTAssertNil((original["user"] as? [String: Any])?["uid"])
        try await sdk.resetUser()
        try await sdk.restoreUserId("later-uid")
        server.setResponseHandler { _ in .init(json: ["campaigns": []]) }
        await sdk.flushQueue()
        XCTAssertEqual(server.recorded.last?.body as? NSDictionary, original as NSDictionary)
        await sdk.offlineEventQueue.stop()
    }

    func testLostResponseRetriesOriginalEventBody() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        sdk.setUser(userId: "original", sessionId: "original-session")
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: [:], disconnect: true) }
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "lost", name: "lost")], pageContext: page)
        let original = try XCTUnwrap(server.recorded.first?.body)
        sdk.setUser(userId: "new", sessionId: "new-session")
        server.reset()
        await sdk.flushQueue()
        XCTAssertEqual(server.recorded.first?.body as? NSDictionary, original as NSDictionary)
        let pending = await sdk.pendingDeliveries()
        XCTAssertEqual(pending, 0)
        await sdk.offlineEventQueue.stop()
    }
}

private final class ReplayQueueReference: @unchecked Sendable { weak var value: OfflineEventQueue? }

extension OfflineEventWireTests {
    private func reloadedQueue(_ fixture: TemporarySDKFixture) -> OfflineEventQueue {
        let reference = ReplayQueueReference()
        let queue = OfflineEventQueue(fileURL: fixture.root.appendingPathComponent("events.json"),
            identityLifetime: EventIdentityLifetime(storage: Prefs.shared), send: { entry in
                guard let queue = reference.value else { throw CancellationError() }
                return try await GravityRepository.instance.sendDeferredEvent(entry, apiKey: fixture.apiKey, queue: queue)
            })
        reference.value = queue
        return queue
    }

    func testUnboundEventCanBindAcrossRestartAndPublishItsCurrentSession() async throws {
        let saved = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(saved, forKey: "gravity_user_id") }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        try await sdk.resetUser()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "cold", name: "cold")], pageContext: page)
        let originalTime = (server.recorded.first?.body["data"] as? [[String: Any]])?.first?["eventTime"] as? String
        await sdk.offlineEventQueue.stop()
        server.setResponseHandler { _ in .init(json: ["campaigns": [], "user": ["uid": "same-lifetime", "ses": "same-session"]]) }
        _ = await GravityRepository.instance.visit(pageContext: page, options: Options(), customerUser: nil)
        let replay = reloadedQueue(fixture)
        server.setResponseHandler { _ in .init(json: ["campaigns": [["campaignId": "stale"]], "user": ["uid": "foreign", "ses": "foreign"]]) }
        let listener = expectation(description: "same-owner deferred response publishes its UID")
        sdk.setUserIdListener { _ in listener.fulfill() }
        defer { sdk.setUserIdListener(nil) }
        await replay.flush()
        let event = try XCTUnwrap(server.recorded.last?.body)
        XCTAssertEqual((event["user"] as? [String: Any])?["uid"] as? String, "same-lifetime")
        XCTAssertEqual((event["data"] as? [[String: Any]])?.first?["eventTime"] as? String, originalTime)
        let owner = GravityRepository.instance.sessionManager.snapshot(customUser: nil).user
        XCTAssertEqual(owner.uid, "foreign")
        XCTAssertEqual(owner.ses, "foreign")
        XCTAssertFalse(server.recorded.contains { $0.path == "/choose" })
        await fulfillment(of: [listener], timeout: 0.1)
        await replay.stop()
    }

    func testResetAndRestoreAreDurableForUnboundEventsAndDeferredReplyIsInert() async throws {
        let saved = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(saved, forKey: "gravity_user_id") }
        for boundary in ["reset", "restore"] {
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize()
            try await sdk.resetUser()
            let server = try RecordingServer()
            try await server.start()
            defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            server.setResponseHandler { _ in .init(json: [:], status: 503) }
            _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "old", name: "old")], pageContext: page)
            let original = try XCTUnwrap(server.recorded.first?.body)
            await sdk.offlineEventQueue.stop()
            if boundary == "reset" { try await sdk.resetUser() }
            else { try await sdk.restoreUserId("later-uid") }
            server.setResponseHandler { _ in .init(json: ["campaigns": [], "user": ["uid": "later-uid", "ses": "later-session"]]) }
            _ = await GravityRepository.instance.visit(pageContext: page, options: Options(), customerUser: nil)
            let replay = reloadedQueue(fixture)
            server.setResponseHandler { _ in .init(json: ["campaigns": [["campaignId": "stale"]], "user": ["uid": "foreign", "ses": "foreign"]]) }
            await replay.flush()
            XCTAssertEqual(server.recorded.last?.body as? NSDictionary, original as NSDictionary, boundary)
            let current = GravityRepository.instance.sessionManager.snapshot(customUser: nil).user
            XCTAssertEqual(current.uid, "later-uid", boundary)
            XCTAssertEqual(current.ses, "later-session", boundary)
            XCTAssertFalse(server.recorded.contains { $0.path == "/choose" })
            await replay.stop()
        }
    }

    func testDeferredAnonymousEventAfterCustomChangeDoesNotInitializeDeviceSession() async throws {
        let saved = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(saved, forKey: "gravity_user_id") }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        try await sdk.resetUser()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "cold", name: "cold")], pageContext: page)
        sdk.setUser(userId: "custom", sessionId: "custom-session")
        server.setResponseHandler { _ in .init(json: ["user": ["uid": "foreign", "ses": "foreign"]]) }
        await sdk.flushQueue()
        let sent = try XCTUnwrap(server.recorded.last?.body["user"] as? [String: Any])
        XCTAssertTrue(sent.isEmpty)
        let owner = GravityRepository.instance.sessionManager.snapshot(customUser: nil).user
        XCTAssertNil(owner.uid)
        XCTAssertNil(owner.ses)
        await sdk.offlineEventQueue.stop()
    }

    func testDeferredUidlessResponseInitializesItsCurrentSession() async throws {
        let saved = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(saved, forKey: "gravity_user_id") }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        try await sdk.resetUser()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "cold", name: "cold")], pageContext: page)
        server.setResponseHandler { _ in .init(json: ["campaigns": [["campaignId": "stale"]], "user": ["uid": "foreign", "ses": "foreign"]]) }
        await sdk.flushQueue()
        let owner = GravityRepository.instance.sessionManager.snapshot(customUser: nil).user
        XCTAssertEqual(owner.uid, "foreign")
        XCTAssertEqual(owner.ses, "foreign")
        XCTAssertFalse(server.recorded.contains { $0.path == "/choose" })
        await sdk.offlineEventQueue.stop()
    }
}

extension OfflineEventWireTests {
    func testSetUserNeverAccessesFailingQueueStorageOrRejectsCustomIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = root.appendingPathComponent("identity-lifetime.json")
        try JSONEncoder().encode(UUID()).write(to: marker)
        var accesses = 0
        let lifetime = EventIdentityLifetime(fileURL: marker,
            write: { _, _ in accesses += 1; throw OfflineQueueError.storageUnavailable })
        let sdk = GravitySDK(apiKey: "blocked-marker", section: "blocked-marker", gravityEventCallback: nil,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil)
        sdk.offlineEventQueue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"), identityLifetime: lifetime,
            write: { _, _ in throw OfflineQueueError.storageUnavailable }, send: { _ in
                XCTFail("no transport should run"); return .status(200)
            })
        GravitySDK.initialize(sdk)
        let original = try Data(contentsOf: marker)
        sdk.setUser(userId: "new-owner", sessionId: "new-session")
        XCTAssertEqual(sdk.user?.custom, "new-owner")
        XCTAssertEqual(sdk.user?.ses, "new-session")
        XCTAssertEqual(accesses, 0, "setUser must perform no queue marker IO")
        XCTAssertEqual(try Data(contentsOf: marker), original)
        await sdk.offlineEventQueue.stop()
    }

    func testSetUserBlocksDeferredBindingInProcessButAllowsBindingAfterRestart() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let marker = fixture.root.appendingPathComponent("identity-lifetime.json")
        let lifetime = EventIdentityLifetime(fileURL: marker)
        let file = fixture.root.appendingPathComponent("isolated-events.json")
        let queue = OfflineEventQueue(fileURL: file, identityLifetime: lifetime, send: { _ in throw URLError(.notConnectedToInternet) })
        sdk.offlineEventQueue = queue
        let anonymous = Data(#"{"user":{},"data":[]}"#.utf8)
        let held = await queue.reserve(body: anonymous, generation: queue.generationToken())
        let entry = try XCTUnwrap(held?.entry)
        let originalMarker = try Data(contentsOf: marker)
        let originalProcess = lifetime.snapshot().processToken
        sdk.setUser(userId: "custom", sessionId: "custom-session")
        XCTAssertNotEqual(lifetime.snapshot().processToken, originalProcess)
        let custom = Data(#"{"user":{"custom":"custom","ses":"custom-session"},"data":[]}"#.utf8)
        let inProcess = try await queue.resolveBody(id: entry.id, body: custom, generation: queue.generationToken())
        XCTAssertEqual(inProcess?.body, anonymous)
        XCTAssertNotEqual(inProcess?.finalAnonymous, true, "process-local boundaries must not be made durable")
        XCTAssertEqual(try Data(contentsOf: marker), originalMarker)
        await queue.stop()
        let fresh = EventIdentityLifetime(fileURL: marker)
        let replay = OfflineEventQueue(fileURL: file, identityLifetime: fresh, send: { _ in throw URLError(.notConnectedToInternet) })
        let device = Data(#"{"user":{"uid":"anonymous-device-uid"},"data":[]}"#.utf8)
        let rebound = try await replay.resolveBody(id: entry.id, body: device, generation: replay.generationToken())
        XCTAssertEqual(rebound?.body, device)
        XCTAssertNotEqual(rebound?.finalAnonymous, true)
        await replay.stop()
    }

}

extension OfflineEventWireTests {
    func testDeferredUnboundEventWaitsForInitializerThenAcceptsItsResponse() async throws {
        let saved = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(saved, forKey: "gravity_user_id") }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        try await sdk.resetUser()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "waiting", name: "waiting")], pageContext: page)
        await sdk.offlineEventQueue.stop()
        let sessions = GravityRepository.instance.sessionManager
        let owner = try await sessions.beginRequest(customUser: nil, generation: sessions.generation)
        server.setResponseHandler { _ in .init(json: ["campaigns": [], "user": ["uid": "foreign"]]) }
        let replay = reloadedQueue(fixture)
        let sending = Task { await replay.flush() }
        let premature = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in server.recorded.count > 1 }, object: nil)
        premature.isInverted = true
        await fulfillment(of: [premature], timeout: 0.1)
        try sessions.accept(User(uid: "initializer-uid", ses: "initializer-session"), for: owner)
        sessions.finish(owner)
        await sending.value
        XCTAssertEqual((server.recorded.last?.body["user"] as? [String: Any])?["uid"] as? String, "initializer-uid")
        XCTAssertEqual(sessions.snapshot(customUser: nil).user.uid, "foreign")
        await replay.stop()
    }
}

extension OfflineEventWireTests {
    func testStoredUidEventAdoptsSameUidSessionAfterInitializer() async throws {
        let saved = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(saved, forKey: "gravity_user_id") }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        try await sdk.restoreUserId("stored-uid")
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let sessions = GravityRepository.instance.sessionManager
        let initializer = try await sessions.beginRequest(customUser: nil, generation: sessions.generation)
        let task = Task { try await sdk.triggerEventNoShow(events: [CustomEvent(type: "cold", name: "cold")], pageContext: page) }
        let reserved = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let data = try? Data(contentsOf: fixture.root.appendingPathComponent("events.json")),
                let entries = try? JSONDecoder().decode([OfflineEventQueue.Entry].self, from: data) else { return false }
            return entries.count == 1
        }, object: nil)
        await fulfillment(of: [reserved], timeout: 2)
        try sessions.accept(User(uid: "stored-uid", ses: "same-session"), for: initializer)
        sessions.finish(initializer)
        _ = try await task.value
        XCTAssertEqual((server.recorded.last?.body["user"] as? [String: String])?["uid"], "stored-uid")
        XCTAssertEqual((server.recorded.last?.body["user"] as? [String: String])?["ses"], "same-session")
        await sdk.offlineEventQueue.stop()
    }

    func testEventDebugLogsIncludeRequestAndFailedResponseWithoutSecrets() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let reporter = GravityRepository(urlSession: URLSession(configuration: .ephemeral),
                                         errorEndpoint: URL(string: server.url + "/error")!)
        sdk.offlineEventQueue = EventQueueRegistry.makeQueue(fileURL: fixture.root.appendingPathComponent("events.json"), apiKey: fixture.apiKey,
            report: { _ = reporter.reportEventQueue($0) })
        sdk.setUser(userId: "log-owner", sessionId: "session")
        server.setResponseHandler { request in
            request.path == "/error" ? .init(json: [:]) : .init(json: ["secret": "RESPONSE_SECRET"], status: 400)
        }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        defer { sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil) }
        let request = expectation(description: "event request debug log")
        let response = expectation(description: "event failed response debug log")
        let summary = expectation(description: "drop summary local log")
        let level = GravityLogger.logLevel
        GravityLogger.configure(.debug)
        defer { GravityLogger.configure(level); sdk.setLogListener(nil) }
        sdk.setLogListener { level, message in
            if message.contains("REQUEST:") && message.contains("/event") { request.fulfill() }
            if message.contains("RESPONSE: 400") { response.fulfill() }
            if message.hasPrefix("[EventQueue] Event queue dropped entries: HTTP 400") { summary.fulfill() }
            XCTAssertFalse(message.contains("RESPONSE_SECRET"))
            XCTAssertFalse(message.contains("Bearer test"))
            XCTAssertFalse(message.contains("queued"))
        }
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "log", name: "log")], pageContext: page)
        await fulfillment(of: [request, response, summary], timeout: 2)
        let reports = await server.waitFor(2).filter { $0.path == "/error" }
        XCTAssertEqual(reports.count, 1)
        XCTAssertEqual(reports.first?.body["message"] as? String, "[EventQueue] Event queue dropped entries: HTTP 400")
        let raw = String(decoding: reports.first?.rawBody ?? Data(), as: UTF8.self)
        XCTAssertFalse(raw.contains("RESPONSE_SECRET"))
        XCTAssertEqual(reports.first?.body["extra"] as? [String: String], ["count": "1", "error": "HTTP 400", "errors": "HTTP 400"])
        await sdk.offlineEventQueue.stop()
    }
}


extension OfflineEventWireTests {
    func testRepeatedTransportFailureIsNotReported() async throws {
        // Network failures are not reported at all, however often they repeat.
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let reports = QueueReportSink()
        sdk.offlineEventQueue = EventQueueRegistry.makeQueue(fileURL: fixture.root.appendingPathComponent("events.json"), apiKey: fixture.apiKey,
            report: reports.add)
        sdk.setUser(userId: "network-owner", sessionId: "network-session")
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        server.setResponseHandler { _ in .init(json: [:], disconnect: true) }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        defer { sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: nil) }
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "network", name: "network")], pageContext: page)
        await sdk.flushQueue()
        await sdk.flushQueue()
        let sends = server.recorded.filter { $0.path == "/event" }.count
        XCTAssertEqual(sends, 3, "the online attempt and one attempt per flush")
        XCTAssertEqual(reports.reports, [])
        await sdk.offlineEventQueue.stop()
    }
}

extension OfflineEventWireTests {
    func testReplayKeepsEnqueueSessionWhenSameUidHasANewerSession() async throws {
        let saved = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(saved, forKey: "gravity_user_id") }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        try await sdk.restoreUserId("same-uid")
        let sessions = GravityRepository.instance.sessionManager
        let first = try await sessions.beginRequest(customUser: nil, generation: sessions.generation)
        try sessions.accept(User(uid: "same-uid", ses: "at-enqueue"), for: first)
        sessions.finish(first)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "frozen-session", name: "frozen-session")], pageContext: page)
        let original = try XCTUnwrap(server.recorded.first?.body)
        XCTAssertEqual((original["user"] as? [String: String])?["ses"], "at-enqueue")
        await sdk.offlineEventQueue.stop()
        try await sdk.restoreUserId("same-uid")
        let next = try await sessions.beginRequest(customUser: nil, generation: sessions.generation)
        try sessions.accept(User(uid: "same-uid", ses: "later-session"), for: next)
        sessions.finish(next)
        server.setResponseHandler { _ in .init(json: ["campaigns": []]) }
        await sdk.flushQueue()
        XCTAssertEqual(server.recorded.last?.body as? NSDictionary, original as NSDictionary)
        XCTAssertEqual(sessions.snapshot(customUser: nil).user.ses, "later-session")
        await sdk.offlineEventQueue.stop()
    }
}

extension OfflineEventWireTests {
    func testLiveAnonymousEventUsesMainSessionAfterResetOrRestoreWhileWaiting() async throws {
        let saved = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(saved, forKey: "gravity_user_id") }
        for restore in [false, true] {
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize()
            try await sdk.resetUser()
            let sessions = GravityRepository.instance.sessionManager
            let initializer = try await sessions.beginRequest(customUser: nil, generation: sessions.generation)
            let server = try RecordingServer()
            try await server.start()
            defer { server.stop() }
            let uid = restore ? "restored" : "reset-result"
            server.setResponseHandler { _ in .init(json: ["campaigns": [], "user": ["uid": uid, "ses": "current-session"]]) }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            let event = Task { try await sdk.triggerEventNoShow(events: [CustomEvent(type: "waiting", name: "waiting")], pageContext: page) }
            let durable = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                guard let data = try? Data(contentsOf: fixture.root.appendingPathComponent("events.json")),
                      let entries = try? JSONDecoder().decode([OfflineEventQueue.Entry].self, from: data) else { return false }
                return entries.count == 1
            }, object: nil)
            await fulfillment(of: [durable], timeout: 2)
            if restore { try await sdk.restoreUserId(uid) } else { try await sdk.resetUser() }
            sessions.finish(initializer)
            _ = try await event.value
            let body = try XCTUnwrap(server.recorded.first?.body)
            let sent = body["user"] as? [String: String] ?? [:]
            XCTAssertEqual(sent, restore ? ["uid": uid] : [:])
            XCTAssertEqual(sessions.snapshot(customUser: nil).user.uid, uid)
            XCTAssertEqual(sessions.snapshot(customUser: nil).user.ses, "current-session")
            await sdk.offlineEventQueue.stop()
        }
    }

    func testColdDeferredEventAndConcurrentVisitShareOneSessionInitializer() async throws {
        let saved = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(saved, forKey: "gravity_user_id") }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        try await sdk.resetUser()
        await sdk.offlineEventQueue.stop()
        let server = try RecordingServer()
        try await server.start()
        defer { server.releaseHeldResponses(); server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "cold", name: "cold")], pageContext: page)
        server.reset()
        server.setResponseHandler { _ in .init(json: ["campaigns": [], "user": ["uid": "shared-uid", "ses": "shared-session"]]) }
        server.holdNextResponse()
        let replay = Task { await sdk.flushQueue() }
        _ = await server.waitFor(1)
        let visit = Task { await GravityRepository.instance.visit(pageContext: self.page, options: Options(), customerUser: nil) }
        let premature = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in server.recorded.count > 1 }, object: nil)
        premature.isInverted = true
        await fulfillment(of: [premature], timeout: 0.1)
        server.releaseHeldResponses()
        await replay.value
        _ = await visit.value
        XCTAssertEqual(server.recorded.map(\.path), ["/event", "/visit"])
        XCTAssertEqual(server.recorded.last?.body["user"] as? [String: String], ["uid": "shared-uid", "ses": "shared-session"])
        await sdk.offlineEventQueue.stop()
    }

    func testDeferredDeliveryDoesNotPostItsOwnRecoveryNotifications() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        sdk.setUser(userId: "known", sessionId: "known-session")
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        for _ in 0..<3 { _ = try await sdk.triggerEventNoShow(events: [], pageContext: page) }
        let notifications = TestRequestRecorder<String>()
        let token = NotificationCenter.default.addObserver(forName: .gravitySDKRequestSucceeded, object: nil, queue: nil) { _ in notifications.append("wake") }
        defer { NotificationCenter.default.removeObserver(token) }
        server.setResponseHandler { _ in .init(json: ["campaigns": []]) }
        await sdk.flushQueue()
        XCTAssertEqual(notifications.values.count, 0)
        XCTAssertEqual(server.recorded.count, 6)
        let pending = await sdk.pendingDeliveries()
        XCTAssertEqual(pending, 0)
    }
}

private final class DeferredWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var refused = false
    var fails: Bool {
        get { lock.lock(); defer { lock.unlock() }; return refused }
        set { lock.lock(); defer { lock.unlock() }; refused = newValue }
    }
    func write(_ data: Data, to url: URL) throws {
        if fails { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
}

/// Retry rule A through the real deferred path (`GravityRepository.sendDeferredEvent`).
extension OfflineEventWireTests {
    private func deferredQueue(_ fixture: TemporarySDKFixture, clocks: TestClocks, sink: QueueReportSink,
                               fault: DeferredWriteFault) -> OfflineEventQueue {
        let reference = ReplayQueueReference()
        let queue = OfflineEventQueue(fileURL: fixture.root.appendingPathComponent("deferred/events.json"),
            now: { clocks.wall }, jitter: { 0.5 }, retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) },
            report: sink.add, identityLifetime: EventIdentityLifetime(storage: Prefs.shared), clock: { clocks.mono },
            monitorFactory: { nil }, write: { try fault.write($0, to: $1) }, send: { entry in
                guard let queue = reference.value else { throw CancellationError() }
                return try await GravityRepository.instance.sendDeferredEvent(entry, apiKey: fixture.apiKey, queue: queue)
            })
        reference.value = queue
        return queue
    }

    private func queueAnonymousEvent(_ queue: OfflineEventQueue) async throws -> OfflineEventQueue.Entry {
        let body = Data(#"{"sec":"test","device":{},"data":[{"name":"anonymous"}],"user":{},"ctx":{},"options":{}}"#.utf8)
        let reservation = await queue.reserve(body: body, generation: queue.generationToken())
        let held = try XCTUnwrap(reservation)
        await queue.release(held)
        return held.entry
    }

    private func storedAttempts(_ fixture: TemporarySDKFixture) throws -> [Int] {
        let file = fixture.root.appendingPathComponent("deferred/events.json")
        return try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file)).map(\.attempts)
    }

    /// (a) No session yet and the network is down (the `/visit` and the anonymous `/event` that
    /// would open the session both lose their connection): no attempt, a network pause, no report.
    func testDeferredAnonymousEventWithoutNetworkIsNotCounted() async throws {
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
        server.setResponseHandler { _ in .init(json: [:], disconnect: true) }
        _ = await GravityRepository.instance.visit(pageContext: page, options: Options(), customerUser: nil)
        XCTAssertNil(GravityRepository.instance.sessionManager.snapshot(customUser: nil).user.ses)
        let clocks = TestClocks(), sink = QueueReportSink(), fault = DeferredWriteFault()
        let queue = deferredQueue(fixture, clocks: clocks, sink: sink, fault: fault)
        _ = try await queueAnonymousEvent(queue)
        await queue.flush()
        XCTAssertEqual(server.recorded.filter { $0.path == "/event" }.count, 1, "control: the event went on the wire")
        XCTAssertEqual(try storedAttempts(fixture), [0])
        let kind = await queue.pauseKindForTests()
        XCTAssertEqual(kind, .network)
        XCTAssertEqual(sink.reports, [])
        await queue.stop()
    }

    /// (b) Binding the device user needs a disk write before the send; the write is refused:
    /// nothing goes on the wire, no attempt is counted, one storage report, a network pause.
    func testDeferredBindingWriteFailureIsNotAnAttempt() async throws {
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
        server.setResponseHandler { _ in .init(json: ["campaigns": [], "user": ["uid": "device-uid", "ses": "device-session"]]) }
        _ = await GravityRepository.instance.visit(pageContext: page, options: Options(), customerUser: nil)
        XCTAssertEqual(GravityRepository.instance.sessionManager.snapshot(customUser: nil).user.uid, "device-uid")
        server.reset()
        let clocks = TestClocks(), sink = QueueReportSink(), fault = DeferredWriteFault()
        let queue = deferredQueue(fixture, clocks: clocks, sink: sink, fault: fault)
        _ = try await queueAnonymousEvent(queue)
        fault.fails = true
        await queue.flush()
        await queue.flush()
        XCTAssertFalse(server.recorded.contains { $0.path == "/event" }, "nothing went on the wire")
        XCTAssertEqual(try storedAttempts(fixture), [0])
        let kind = await queue.pauseKindForTests()
        XCTAssertEqual(kind, .network)
        XCTAssertEqual(sink.reports, Array(repeating: .storageFailure(.write, type: "CocoaError"), count: 4))
        fault.fails = false
        await queue.flush()
        let event = try XCTUnwrap(server.recorded.last { $0.path == "/event" }?.body)
        XCTAssertEqual((event["user"] as? [String: Any])?["uid"] as? String, "device-uid", "control: the binding is what was refused")
        await queue.stop()
    }
}
