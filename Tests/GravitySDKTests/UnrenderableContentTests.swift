import XCTest
import UIKit
@testable import GravitySDK

final class UnrenderableContentTests: XCTestCase {
    private func content(_ id: String, elements: [Any], method: String = "fullScreen", step: Int? = nil) throws -> CampaignContent {
        var json: [String: Any] = ["contentId": id, "deliveryMethod": method, "contentType": "native",
            "variables": ["elements": elements]]
        if let step { json["step"] = step }
        return try JSONDecoder().decode(CampaignContent.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @MainActor func testAutomaticUnknownRootsSkipToNextCampaignWithoutImpression() async throws {
        for elements: [Any] in [[NSNull()], [["type": "future-element"]]] {
            for event in [false, true] {
                let fixture = TemporarySDKFixture()
                let server = try RecordingServer(); try await server.start()
                let impressions = TestRequestRecorder<String>()
                let sdk = fixture.initialize(callback: {
                    if let event = $0 as? ContentImpressionEvent { impressions.append(event.content.contentId) }
                }, proxyUrl: server.url)
                sdk.setUser(userId: "local", sessionId: "session")
                server.setResponseHandler { request in
                    if request.path == "/visit" || request.path == "/event" {
                        return .init(json: ["campaigns": [["campaignId": "A", "priority": 2], ["campaignId": "B", "priority": 1]]])
                    }
                    let id = (request.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String ?? "invalid"
                    return .init(json: ["data": [["payload": [["campaignId": id, "experienceId": "e", "variationId": "v", "decisionId": "d",
                        "contents": [["contentId": id, "deliveryMethod": id == "A" ? "fullScreen" : "modal", "contentType": "native",
                            "variables": ["elements": id == "A" ? elements : [["type": "text", "text": "B"]]]]]]]]]])
                }
                let host = UIViewController()
                let window = UIWindow(frame: UIScreen.main.bounds)
                window.rootViewController = host; window.makeKeyAndVisible()
                defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; server.stop(); withExtendedLifetime(fixture) {} }
                let page = PageContext(type: .other, data: [], location: "/unrenderable")
                let task = try XCTUnwrap(event ? sdk.triggerEventTask(events: [], pageContext: page, viewController: host)
                    : sdk.trackViewTask(pageContext: page, viewController: host))
                await task.value
                XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.compactMap {
                    ($0.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String
                }, ["A", "B"])
                XCTAssertEqual((host.presentedViewController as? InAppHostingController<GravityModalContent>)?.rootView.content.contentId, "B")
                XCTAssertFalse(impressions.values.contains("A"))
            }
        }
    }

    @MainActor func testPreparationCannotTurnRenderableContentIntoEmptyInApp() async throws {
        let fixture = TemporarySDKFixture()
        let empty = try content("prepared", elements: [NSNull()])
        let sdk = fixture.initialize(GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil,
            inAppPreparation: InAppPreparation { _, _ in empty },
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("queue.json"))))
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
        let valid = try content("valid", elements: [["type": "text", "text": "Hello"]])
        let shown = await sdk.prepareAndShowBackendContent(host, valid, Campaign(), revision: sdk.currentPresentationRevision)
        XCTAssertFalse(shown)
        XCTAssertNil(host.presentedViewController)
    }

    @MainActor func testOpenStepToUnknownContentKeepsCurrentStep() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
        let first = try content("first", elements: [["type": "text", "text": "First"]], method: "modal")
        let empty = try content("empty", elements: [NSNull()], step: 1)
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "A", experienceId: "e", variationId: "v", decisionId: "d", contents: [first, empty])])
        XCTAssertTrue(sdk.showBackendContent(host, first, campaign))
        let source = try XCTUnwrap(host.presentedViewController as? InAppHostingController<GravityModalContent>)
        var dismissals = 0
        sdk.onClickHandler(onClickModel: OnClickModel(action: .openStep, step: 1, closeOnClick: false), content: first, campaign: campaign,
            viewController: host, dismissForStep: { completion in dismissals += 1; completion(false) })
        let kept = expectation(description: "source survives invalid target")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { kept.fulfill() }
        await fulfillment(of: [kept], timeout: 2)
        XCTAssertEqual(dismissals, 0)
        XCTAssertTrue(host.presentedViewController === source)
    }

    @MainActor func testPreparedEmptyOpenStepKeepsModalAndSnackbarSources() async throws {
        for modal in [true, false] {
            let fixture = TemporarySDKFixture()
            let prepared = expectation(description: "Target prepared before removing source")
            let empty = try content("empty", elements: [NSNull()])
            let sdk = fixture.initialize(GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
                productViewBuilder: nil, productFilter: nil, uiSettings: nil,
                inAppPreparation: InAppPreparation { _, _ in prepared.fulfill(); return empty },
                visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("queue.json"))))
            let first = try content("first", elements: [["type": "text", "text": "First"]], method: modal ? "modal" : "snackbar")
            let target = try content("target", elements: [["type": "text", "text": "Target"]], step: 1)
            let campaign = Campaign(payload: [CampaignVariation(campaignId: "A", experienceId: "e", variationId: "v", decisionId: "d", contents: [first, target])])
            let host = UIViewController()
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = host; window.makeKeyAndVisible()
            defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
            var dismissals = 0
            let dismissStep: ((@escaping (Bool) -> Void) -> Void)? = modal ? { completion in dismissals += 1; completion(false) } : nil
            sdk.onClickHandler(onClickModel: OnClickModel(action: .openStep, step: 1, closeOnClick: false), content: first, campaign: campaign,
                viewController: host, dismissForStep: dismissStep, dismissCallback: { dismissals += 1 })
            await fulfillment(of: [prepared], timeout: 3)
            let settled = expectation(description: "Preparation returned")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { settled.fulfill() }
            await fulfillment(of: [settled], timeout: 1)
            XCTAssertEqual(dismissals, 0, "modal=\(modal)")
            XCTAssertNil(host.presentedViewController)
        }
    }
}
