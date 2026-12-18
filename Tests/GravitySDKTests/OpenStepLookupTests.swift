import XCTest
import UIKit
@testable import GravitySDK

@MainActor final class OpenStepLookupTests: XCTestCase {
    func testSharedLookupVectorsThroughOrdinaryOpenStep() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "open-step-lookup", withExtension: "json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let vectors = try XCTUnwrap(root["vectors"] as? [[String: Any]])
        XCTAssertEqual(vectors.count, 5)
        for vector in vectors {
            let id = try XCTUnwrap(vector["id"] as? String)
            let input = try XCTUnwrap(vector["input"] as? [String: Any])
            let expected = try XCTUnwrap(vector["expectedOutcome"] as? [String: Any])
            let expectedTarget = expected["targetContentId"] as? String
            let data = try JSONSerialization.data(withJSONObject: try XCTUnwrap(input["campaign"]))
            let campaign = try JSONDecoder().decode(Campaign.self, from: data)
            let source = try XCTUnwrap(campaign.payload.first?.contents.first)
            var selected: [String] = []
            let prepared = expectedTarget.map { _ in expectation(description: id + " selected target") }
            let fixture = TemporarySDKFixture()
            let sdk = GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
                productViewBuilder: nil, productFilter: nil, uiSettings: nil,
                inAppPreparation: InAppPreparation { content, _ in
                    await MainActor.run { selected.append(content.contentId); prepared?.fulfill() }
                    return nil
                }, visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("wrimp.json")))
            fixture.initialize(sdk)
            let host = UIViewController()
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = host; window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            sdk.onClickHandler(onClickModel: OnClickModel(action: .openStep, step: input["step"] as? Int, closeOnClick: false),
                content: source, campaign: campaign, viewController: host)
            if let prepared { await fulfillment(of: [prepared], timeout: 2) }
            XCTAssertEqual(selected, expectedTarget.map { [$0] } ?? [], id)
        }
    }
    func testTooltipSourceSelectsLaterStepWithoutChoosingRootAgain() async throws {
        let fixture = TemporarySDKFixture()
        let prepared = expectation(description: "Only the selected step is prepared")
        var selected: [String] = []
        let sdk = GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil,
            inAppPreparation: InAppPreparation { content, _ in
                await MainActor.run { selected.append(content.contentId); prepared.fulfill() }
                return nil
            }, visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json")))
        fixture.initialize(sdk)
        let source = CampaignContent(contentId: "root", deliveryMethod: .tooltip, contentType: "native", step: nil)
        let target = CampaignContent(contentId: "selected-step", deliveryMethod: .modal, contentType: "native", step: 2,
            variables: Variables(elements: [Element(type: .text, text: "Selected step")]))
        let campaign = Campaign(payload: [
            CampaignVariation(campaignId: "c", experienceId: "e", variationId: "first", decisionId: "d", contents: [source]),
            CampaignVariation(campaignId: "c", experienceId: "e", variationId: "second", decisionId: "d", contents: [target])
        ])
        let host = UIViewController(); let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
        sdk.onClickHandler(onClickModel: OnClickModel(action: .openStep, step: 2, closeOnClick: false),
            content: source, campaign: campaign, viewController: host)
        await fulfillment(of: [prepared], timeout: 2)
        XCTAssertEqual(selected, ["selected-step"])
    }

    func testMissingOrdinaryStepPreservesCloseOnClickRules() {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        for method: DeliveryMethod in [.modal, .bottomSheet, .fullScreen, .snackBar] {
            for closeOnClick in [false, true] {
                for hasStepDismiss in [false, true] {
                    let source = CampaignContent(contentId: "source", deliveryMethod: method, contentType: "native", step: nil)
                    var closes = 0, transfers = 0
                    let stepDismiss: ((@escaping (Bool) -> Void) -> Void)? = hasStepDismiss ? { done in transfers += 1; done(true) } : nil
                    sdk.onClickHandler(onClickModel: OnClickModel(action: .openStep, step: 99, closeOnClick: closeOnClick),
                        content: source, campaign: Campaign(), viewController: UIViewController(),
                        dismissForStep: stepDismiss, dismissCallback: { closes += 1 })
                    XCTAssertEqual(closes, closeOnClick ? 1 : 0, "\(method) / stepDismiss=\(hasStepDismiss)")
                    XCTAssertEqual(transfers, 0)
                }
            }
        }
    }

}
