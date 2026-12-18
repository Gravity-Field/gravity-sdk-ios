import XCTest
import UIKit
@testable import GravitySDK

final class RequestedVariationTests: XCTestCase {
    private let page = PageContext(type: .other, data: [], location: "/variation")

    private func variation(_ id: String, empty: Bool = false, step: Int? = nil, base: String) -> [String: Any] {
        var content: [String: Any] = ["contentId": id, "deliveryMethod": "modal", "contentType": "native",
            "variables": ["elements": [["type": "text", "text": id]]],
            "events": [["type": "visible_impression", "urls": [base + "/visible/" + id]]]]
        if let step { content["step"] = step }
        return ["campaignId": id, "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": empty ? [] : [content]]
    }

    @MainActor func testAutomaticShowUsesRequestedVariationForRootEventsAndProtection() async throws {
        for emptyOther in [false, true] {
            let fixture = TemporarySDKFixture()
            let server = try RecordingServer(); try await server.start()
            let visibleCampaigns = TestRequestRecorder<String>()
            let appeared = expectation(description: "Visible impression callback delivered")
            let sdk = fixture.initialize(callback: {
                if let event = $0 as? ContentVisibleImpressionEvent {
                    visibleCampaigns.append(event.campaign.payload.first?.campaignId ?? "nil")
                    appeared.fulfill()
                }
            }, proxyUrl: server.url)
            sdk.setUser(userId: "local", sessionId: "session")
            await sdk.visibleImpressionDelivery.stop()
            let response: [String: Any] = ["data": [["payload": [variation("other", empty: emptyOther, base: server.url),
                variation("B", base: server.url), variation("later", step: 1, base: server.url)]]]]
            server.setResponseHandler { request in
                .init(json: request.path == "/choose" ? response : ["campaigns": [["campaignId": "B"]]])
            }
            let host = UIViewController()
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = host; window.makeKeyAndVisible()
            defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; server.stop(); withExtendedLifetime(fixture) {} }
            await sdk.triggerEventTask(events: [], pageContext: page, viewController: host)?.value
            let modal = try XCTUnwrap(host.presentedViewController as? InAppHostingController<GravityModalContent>)
            XCTAssertEqual(modal.rootView.content.contentId, "B")
            XCTAssertEqual(modal.rootView.campaign.payload.first?.campaignId, "B")
            XCTAssertEqual(Set(modal.rootView.campaign.payload.map(\.campaignId)), ["other", "B", "later"], "Retain cross-variation open_step targets")
            let opening = sdk.makeModalImpressionSession(modal.rootView.content, modal.rootView.campaign)
            opening.confirmFrame(isActive: true)
            await fulfillment(of: [appeared], timeout: 3)
            await sdk.visibleImpressionDelivery.store?.waitForPendingWrites()
            XCTAssertEqual(sdk.visibleImpressionDelivery.store?.entries.map(\.campaignId), ["B"])
            XCTAssertEqual(visibleCampaigns.values, ["B"])
            let request = sdk.presentationGate.passiveRequest()
            XCTAssertNil(sdk.presentationGate.reserve(campaignId: "B", request: request))
            XCTAssertNotNil(sdk.presentationGate.reserve(campaignId: "other", request: request))
        }
    }

    @MainActor func testNoShowAcceptsRequestedVariationAfterEmptyOtherAndKeepsRawPayload() async throws {
        for event in [false, true] {
            let fixture = TemporarySDKFixture()
            let server = try RecordingServer(); try await server.start()
            let sdk = fixture.initialize(proxyUrl: server.url)
            sdk.setUser(userId: "local", sessionId: "session")
            let response: [String: Any] = ["data": [["payload": [variation("other", empty: true, base: server.url), variation("B", base: server.url)]]]]
            server.setResponseHandler { request in .init(json: request.path == "/choose" ? response : ["campaigns": [["campaignId": "B"]]]) }
            defer { server.stop(); withExtendedLifetime(fixture) {} }
            let result = try await (event ? sdk.triggerEventNoShow(events: [], pageContext: page) : sdk.trackViewNoShow(pageContext: page))
            XCTAssertEqual(result?.data.data.first?.payload.first?.campaignId, "B")
            XCTAssertEqual(result?.json["data"]?.arrayValue?.first?["payload"]?.arrayValue?.first?["campaignId"]?.stringValue, "other")
        }
    }

    @MainActor func testPreparedContentIDCannotChangeSelectedCampaignProtection() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        defer { withExtendedLifetime(fixture) {} }
        await sdk.visibleImpressionDelivery.stop()
        let original = CampaignContent(contentId: "B-root", deliveryMethod: .modal, contentType: "native", step: nil,
            variables: Variables(elements: [Element(type: .text, text: "B")]))
        // A preparation handler may replace the content ID. It still belongs to the selected B request.
        let prepared = CampaignContent(contentId: "other-root", deliveryMethod: .modal, contentType: "native", step: nil,
            variables: original.variables, events: [Event(type: .visibleImpression, urls: ["http://127.0.0.1:9/visible"])])
        let selected = Campaign(payload: [
            CampaignVariation(campaignId: "B", experienceId: "e", variationId: "b", decisionId: "d", contents: [original]),
            CampaignVariation(campaignId: "other", experienceId: "e", variationId: "o", decisionId: "d", contents: [prepared])
        ])
        let opening = sdk.makeModalImpressionSession(prepared, selected)
        opening.confirmFrame(isActive: true)
        await sdk.visibleImpressionDelivery.store?.waitForPendingWrites()
        XCTAssertEqual(sdk.visibleImpressionDelivery.store?.entries.map(\.campaignId), ["B"])
    }

    @MainActor func testSelectorSkipsUnusableVariationAndRetainsOtherStepTargets() async throws {
        for delivery: String? in [nil, "unknown", "snackbar"] {
            try await checkSelectorSkippingUnusableVariation(delivery: delivery)
        }
    }

    @MainActor private func checkSelectorSkippingUnusableVariation(delivery: String?) async throws {
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        let prepared = TestRequestRecorder<String>()
        let sdk = fixture.initialize(GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil,
            inAppPreparation: InAppPreparation { content, campaign in
                prepared.append(content.contentId)
                XCTAssertEqual(campaign.payload.first?.campaignId, "B")
                XCTAssertEqual(campaign.payload.count, 3)
                return nil
            }, visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("queue.json"))))
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "local", sessionId: "session")
        var other = variation("other", empty: delivery == nil, base: server.url)
        if let delivery {
            var content = (other["contents"] as! [[String: Any]])[0]
            content["deliveryMethod"] = delivery
            other["contents"] = [content]
        }
        let payload = [other, variation("B", base: server.url), variation("later", step: 1, base: server.url)]
        server.setResponseHandler { _ in .init(json: ["data": [["selector": "anchor", "payload": payload]]]) }
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; server.stop(); withExtendedLifetime(fixture) {} }
        await sdk.fetchAnchorContent(selector: "anchor", viewController: host)
        XCTAssertEqual(prepared.values, ["B"])
    }
}
