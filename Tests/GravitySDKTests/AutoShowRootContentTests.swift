import XCTest
import UIKit
@testable import GravitySDK

final class AutoShowRootContentTests: XCTestCase {
    @MainActor func testMalformedOrMissingRootCannotOpenAtALaterStep() async throws {
        for event in [false, true] {
            for malformedRoot in [false, true] {
                let fixture = TemporarySDKFixture()
                let server = try RecordingServer(); try await server.start()
                let impressions = TestRequestRecorder<String>()
                let loads = TestRequestRecorder<String>()
                let sdk = fixture.initialize(callback: { event in
                    if let load = event as? ContentLoadEvent { loads.append(load.content.contentId) }
                    if let impression = event as? ContentImpressionEvent {
                        impressions.append(impression.content.contentId)
                    }
                }, proxyUrl: server.url)
                sdk.setUser(userId: "local", sessionId: "session")
                let host = UIViewController()
                let window = UIWindow(frame: UIScreen.main.bounds)
                window.rootViewController = host; window.makeKeyAndVisible()
                defer {
                    host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil
                    server.stop(); withExtendedLifetime(fixture) {}
                }
                let endpoint = server.url
                let loadedB = expectation(description: "B load URL")
                let loadedA = expectation(description: "No skipped A load URL")
                loadedA.isInverted = true
                server.observeRequests { request in
                    if request.path == "/load/B" { loadedB.fulfill() }
                    if request.path.hasPrefix("/load/A") { loadedA.fulfill() }
                }
                server.setResponseHandler { request in
                    if request.path.hasPrefix("/load/") { return .init(json: [:]) }
                    if request.path == "/visit" || request.path == "/event" {
                        return .init(json: ["campaigns": [["campaignId": "A", "priority": 2], ["campaignId": "B", "priority": 1]]])
                    }
                    let id = (request.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String ?? "invalid"
                    var content: [String: Any] = ["contentId": id, "deliveryMethod": "modal", "contentType": "native",
                        "variables": ["elements": [["type": "text", "text": id]], "onLoad": ["action": "load"]],
                        "events": [["type": "load", "urls": [endpoint + "/load/" + (id == "A" ? "A-step" : id)]]]]
                    if id == "A" { content["step"] = 1; content["contentId"] = "A-step" }
                    var contents: [[String: Any]] = [content]
                    if id == "A" && malformedRoot {
                        contents.insert(["contentId": "A-root", "deliveryMethod": "modal", "contentType": "native", "variables": "broken"], at: 0)
                    }
                    return .init(json: ["data": [["payload": [["campaignId": id, "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": contents]]]]])
                }
                let page = PageContext(type: .other, data: [], location: "/root")
                let task = try XCTUnwrap(event ? sdk.triggerEventTask(events: [], pageContext: page, viewController: host)
                    : sdk.trackViewTask(pageContext: page, viewController: host))
                await task.value
                let choices = server.recorded.filter { $0.path == "/choose" }.compactMap {
                    ($0.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String
                }
                XCTAssertEqual(choices, ["A", "B"], "event=\(event), malformed=\(malformedRoot)")
                let modal = host.presentedViewController as? InAppHostingController<GravityModalContent>
                XCTAssertEqual(modal?.rootView.content.contentId, "B")
                await fulfillment(of: [loadedB], timeout: 3)
                await fulfillment(of: [loadedA], timeout: 0.1)
                XCTAssertEqual(loads.values, ["B"])
                XCTAssertFalse(server.recorded.contains { $0.path.hasPrefix("/load/A") })
                XCTAssertFalse(impressions.values.contains { $0.hasPrefix("A") })
                XCTAssertFalse(server.recorded.contains { $0.path.contains("impression/A") })
            }
        }
    }

    @MainActor func testManualStepOnlyFetchAndAutomaticEmptyRootsKeepLoadNotifications() async throws {
        for mode in ["manual", "view", "event"] {
            let fixture = TemporarySDKFixture()
            let server = try RecordingServer(); try await server.start()
            let loads = TestRequestRecorder<String>()
            let sdk = fixture.initialize(callback: { event in
                if let load = event as? ContentLoadEvent { loads.append(load.content.contentId) }
            }, proxyUrl: server.url)
            sdk.setUser(userId: "local", sessionId: "session")
            let endpoint = server.url
            server.setResponseHandler { request in
                if request.path.hasPrefix("/load/") { return .init(json: [:]) }
                if request.path == "/visit" || request.path == "/event" {
                    return .init(json: ["campaigns": [["campaignId": "A"]]])
                }
                let step: [String: Any] = ["contentId": "step", "step": 1, "deliveryMethod": "modal", "contentType": "native",
                    "variables": ["onLoad": ["action": "load"]],
                    "events": [["type": "load", "urls": [endpoint + "/load/step"]]]]
                var contents = [step]
                if mode != "manual" {
                    contents.insert(["contentId": "root", "deliveryMethod": "modal", "contentType": "native",
                        "variables": ["elements": [], "onLoad": ["action": "load"]],
                        "events": [["type": "load", "urls": [endpoint + "/load/root"]]]], at: 0)
                }
                return .init(json: ["data": [["payload": [["campaignId": "A", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": contents]]]]])
            }
            let host = UIViewController()
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = host; window.makeKeyAndVisible()
            defer {
                window.isHidden = true; window.rootViewController = nil
                server.stop(); withExtendedLifetime(fixture) {}
            }
            let page = PageContext(type: .other, data: [], location: "/load-controls")
            if mode == "manual" {
                let response = await sdk.getContentByCampaignId("A", page)
                XCTAssertNotNil(response)
            } else {
                let task = try XCTUnwrap(mode == "event" ? sdk.triggerEventTask(events: [], pageContext: page, viewController: host)
                    : sdk.trackViewTask(pageContext: page, viewController: host))
                await task.value
            }
            let expected = mode == "manual" ? ["step"] : ["root", "step"]
            let sent = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                Set(server.recorded.filter { $0.path.hasPrefix("/load/") }.map(\.path)) == Set(expected.map { "/load/" + $0 })
            }, object: nil)
            await fulfillment(of: [sent], timeout: 3)
            XCTAssertEqual(loads.values.sorted(), expected)
            XCTAssertNil(host.presentedViewController)
            await sdk.offlineEventQueue.stop()
        }
    }
}
