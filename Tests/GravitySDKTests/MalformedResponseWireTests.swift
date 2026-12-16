import XCTest
import UIKit
@testable import GravitySDK

final class MalformedResponseWireTests: XCTestCase {
    func testTrackingAndChooseSkipMalformedSiblingsAndLoadTheValidCampaign() async throws {
        let savedUID = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(savedUID, forKey: "gravity_user_id") }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let page = PageContext(type: .other, data: [], location: "malformed-wire")
        let content: [String: Any] = ["contentId": "valid", "contentType": "native", "deliveryMethod": "inline"]
        let variation: [String: Any] = ["campaignId": "valid", "experienceId": "e", "variationId": "v", "decisionId": "d",
            "contents": [42, content]]
        server.setResponseHandler { request in
            if request.path == "/choose" {
                return .init(json: ["data": [42, ["payload": "broken"], ["payload": [42, ["campaignId": 42], variation]]]])
            }
            return .init(json: ["campaigns": [42, ["campaignId": 42], ["campaignId": "bad", "trigger": 42],
                ["campaignId": "valid", "trigger": "screenview", "priority": "9.8", "delayTime": "1.9"]]])
        }
        let visit = try await sdk.trackViewNoShow(pageContext: page)
        let event = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "test", name: "test")], pageContext: page)
        for response in [visit, event] {
            let loaded = try XCTUnwrap(response)
            XCTAssertEqual(loaded.data.data.count, 1)
            XCTAssertEqual(loaded.data.data.first?.payload.count, 1)
            XCTAssertEqual(loaded.data.data.first?.payload.first?.contents.map(\.contentId), ["valid"])
            XCTAssertEqual(loaded.delayTime, 1)
        }
        let chosen = server.recorded.filter { $0.path == "/choose" }.compactMap {
            ($0.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String
        }
        XCTAssertEqual(chosen, ["valid", "valid"])
        XCTAssertEqual(server.recorded.filter { $0.path == "/visit" }.count, 1)
        XCTAssertEqual(server.recorded.filter { $0.path == "/event" }.count, 1)
    }
    @MainActor func testBatchedAndAnchorRequestsKeepValidNestedSiblings() async throws {
        let fixture = TemporarySDKFixture()
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let sdk = fixture.initialize(repository: repo)
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "local", sessionId: "session")
        let page = PageContext(type: .other, data: [], location: "/malformed-batch")
        server.setResponseHandler { request in
            let items = request.body["data"] as? [[String: Any]] ?? []
            let campaigns: [[String: Any]] = items.map { item in
                let selector = item["selector"] as? String ?? "campaign"
                return ["selector": selector, "payload": [42, ["campaignId": item["campaignId"] as? String ?? selector,
                    "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [false,
                    ["contentId": selector, "deliveryMethod": "inline", "contentType": "native",
                     "items": [false, ["id": "kept"]]]]]]]
            }
            return .init(json: ["data": campaigns])
        }
        async let first = sdk.getContentBySelector(selector: "first", pageContext: page)
        async let second = sdk.getContentByCampaignId("second", page)
        try await awaitChooseWaiters(repo, 2); clock.advance(10)
        let results = await (first, second)
        XCTAssertEqual(results.0?.data.first?.payload.first?.contents.first?.contentId, "first")
        XCTAssertEqual(results.1?.data.first?.payload.first?.contents.first?.items?.map(\.id), ["kept"])
        XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 1)
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let warnings = TestRequestRecorder<String>()
        let previousLevel = GravityLogger.logLevel
        GravityLogger.configure(.debug)
        defer { GravityLogger.configure(previousLevel) }
        sdk.logListener = { _, message in if message.contains("Warning: skipped malformed") { warnings.append(message) } }
        let anchor = Task { await sdk.fetchAnchorContent(selector: "anchor", pageContext: page, viewController: host) }
        try await awaitChooseWaiters(repo, 1); clock.advance(10)
        await anchor.value
        XCTAssertEqual(warnings.values.count, 3)
        XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 2)
    }

}
