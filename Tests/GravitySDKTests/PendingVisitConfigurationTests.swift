import XCTest
@testable import GravitySDK

final class PendingVisitConfigurationTests: XCTestCase {
    private enum Kind: CaseIterable {
        case visit, event, noShowVisit, noShowEvent, selector, selectorDetails, campaign, campaignDetails, group
        var isTracking: Bool {
            switch self { case .visit, .event, .noShowVisit, .noShowEvent: return true; default: return false }
        }
    }
    private let page = PageContext(type: .other, data: [], location: "/pending-initialize")

    @MainActor func testRequestsWaitingForSessionKeepTheirOriginalInitializeParameters() async throws {
        let savedUID = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(savedUID, forKey: "gravity_user_id") }
        for kind in Kind.allCases {
            let a = TemporarySDKFixture(apiKey: "key-A", section: "section-A")
            let b = TemporarySDKFixture(apiKey: "key-B", section: "section-B")
            let serverA = try RecordingServer(), serverB = try RecordingServer()
            try await serverA.start(); try await serverB.start()
            defer { serverA.stop(); serverB.stop() }
            let sdk = a.initialize()
            try await sdk.resetUser()
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: serverA.url)
            let sessions = GravityRepository.instance.sessionManager
            let startup = try await sessions.beginRequest(customUser: nil, generation: sessions.generation)
            defer { sessions.finish(startup) }
            let operation: Task<Void, Never>
            switch kind {
            case .visit: operation = try XCTUnwrap(sdk.trackViewTask(pageContext: page))
            case .event: operation = try XCTUnwrap(sdk.triggerEventTask(events: [], pageContext: page))
            default:
                operation = Task { [self] in
                    switch kind {
                    case .noShowVisit: _ = try? await sdk.trackViewNoShow(pageContext: page)
                    case .noShowEvent: _ = try? await sdk.triggerEventNoShow(events: [], pageContext: page)
                    case .selector: _ = await sdk.getContentBySelector(selector: "pending", pageContext: page)
                    case .selectorDetails: _ = await sdk.getContentBySelectorWithDetails(selector: "pending", pageContext: page)
                    case .campaign: _ = await sdk.getContentByCampaignId("pending", page)
                    case .campaignDetails: _ = await sdk.getContentByCampaignIdWithDetails("pending", page)
                    case .group: _ = await sdk.getContentByGroupSelector(groupSelector: "pending", pageContext: page)
                    default: break
                    }
                }
            }
            let deadline = Date().addingTimeInterval(3)
            while sessions.parkedRequestCount == 0 && Date() < deadline { await Task.yield() }
            XCTAssertEqual(sessions.parkedRequestCount, 1, "request is waiting for session: \(kind)")
            XCTAssertTrue(serverA.recorded.isEmpty)
            let replacement = b.initialize()
            replacement.setOptions(options: nil, contentSettings: nil, proxyUrl: serverB.url)
            try sessions.accept(User(uid: "startup-user", ses: "startup-session"), for: startup)
            sessions.finish(startup)
            await operation.value
            if !kind.isTracking {
                XCTAssertTrue(serverA.recorded.isEmpty, "pending content remains cancelled: \(kind)")
                XCTAssertTrue(serverB.recorded.isEmpty, "pending content never migrates to B: \(kind)")
                continue
            }
            let keepsAddress = kind == .visit || kind == .noShowVisit
            let requests = keepsAddress ? serverA.recorded : serverB.recorded
            XCTAssertEqual(requests.count, 1, "request leaves once: \(kind)")
            XCTAssertTrue((keepsAddress ? serverB.recorded : serverA.recorded).isEmpty)
            XCTAssertEqual(requests.first?.body["sec"] as? String, "section-A", "\(kind)")
            XCTAssertEqual(requests.first?.headers["authorization"], "Bearer key-A", "\(kind)")
        }
    }
    @MainActor func testTrackingCapturesParametersBeforeItsTaskStarts() async throws {
        for event in [false, true] {
            let a = TemporarySDKFixture(apiKey: "key-A", section: "section-A")
            let b = TemporarySDKFixture(apiKey: "key-B", section: "section-B")
            let serverA = try RecordingServer(), serverB = try RecordingServer()
            try await serverA.start(); try await serverB.start()
            defer { serverA.stop(); serverB.stop() }
            let sdk = a.initialize()
            sdk.setUser(userId: "known", sessionId: "session")
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: serverA.url)
            let task = try XCTUnwrap(event ? sdk.triggerEventTask(events: [], pageContext: page) : sdk.trackViewTask(pageContext: page))
            let replacement = b.initialize()
            replacement.setOptions(options: nil, contentSettings: nil, proxyUrl: serverB.url)
            await task.value
            let requests = event ? serverB.recorded : serverA.recorded
            XCTAssertEqual(requests.count, 1)
            XCTAssertTrue((event ? serverA.recorded : serverB.recorded).isEmpty)
            XCTAssertEqual(requests.first?.body["sec"] as? String, "section-A")
            XCTAssertEqual(requests.first?.headers["authorization"], "Bearer key-A")
        }
    }

    @MainActor func testDispatchedContentKeepsAParametersAndReturnsNilAfterReinitialize() async throws {
        for kind in Kind.allCases where !kind.isTracking {
            let a = TemporarySDKFixture(apiKey: "key-A", section: "section-A")
            let b = TemporarySDKFixture(apiKey: "key-B", section: "section-B")
            let serverA = try RecordingServer(), serverB = try RecordingServer()
            try await serverA.start(); try await serverB.start()
            defer { serverA.stop(); serverB.stop() }
            let sdk = a.initialize()
            try await sdk.resetUser()
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: serverA.url)
            serverA.reset(content: [["payload": [["campaignId": "pending", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [[
                "contentId": "old", "contentType": "native", "deliveryMethod": "inline", "variables": ["elements": [["type": "text", "text": "old"]]]
            ]]]]]])
            serverA.holdNextResponse()
            let operation = Task { [self] in
                switch kind {
                case .selector: return await sdk.getContentBySelector(selector: "pending", pageContext: page) != nil
                case .selectorDetails: return await sdk.getContentBySelectorWithDetails(selector: "pending", pageContext: page) != nil
                case .campaign: return await sdk.getContentByCampaignId("pending", page) != nil
                case .campaignDetails: return await sdk.getContentByCampaignIdWithDetails("pending", page) != nil
                case .group: return await sdk.getContentByGroupSelector(groupSelector: "pending", pageContext: page) != nil
                default: return false
                }
            }
            let sent = await serverA.waitFor(1)
            XCTAssertEqual(sent.first?.body["sec"] as? String, "section-A", "\(kind)")
            XCTAssertEqual(sent.first?.headers["authorization"], "Bearer key-A", "\(kind)")
            let replacement = b.initialize()
            replacement.setOptions(options: nil, contentSettings: nil, proxyUrl: serverB.url)
            serverA.releaseHeldResponses()
            let returnedContent = await operation.value
            XCTAssertFalse(returnedContent, "stale content result remains nil: \(kind)")
            XCTAssertTrue(serverB.recorded.isEmpty)
        }
    }

}
