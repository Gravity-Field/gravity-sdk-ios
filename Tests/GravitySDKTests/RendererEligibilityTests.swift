import XCTest
import UIKit
@testable import GravitySDK

@MainActor final class RendererEligibilityTests: XCTestCase {
    private func decode(_ elements: [[String: Any]], method: String = "fullScreen", template: String? = nil) throws -> CampaignContent {
        var body: [String: Any] = ["contentId": "empty", "deliveryMethod": method, "contentType": "native",
            "variables": ["frameUI": ["container": [:]], "elements": elements]]
        if let template { body["templateSystemName"] = template }
        return try JSONDecoder().decode(CampaignContent.self, from: JSONSerialization.data(withJSONObject: body))
    }
    func testOnlyCertainlyEmptyRendererInputsAreRejected() throws {
        let fixture = TemporarySDKFixture(); let sdk = fixture.initialize()
        let host = UIViewController(); let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
        let inputs: [[[String: Any]]] = [[["type": "productsContainer"]], [["type": "future"]]]
        for elements in inputs {
            let content = try decode(elements)
            XCTAssertFalse(sdk.showBackendContent(host, content, Campaign()), "\(elements)")
            host.dismiss(animated: false)
        }
        let snackbar = try decode([["type": "button", "text": "Unrendered"]], method: "snackbar", template: "snackbar-1")
        XCTAssertTrue(sdk.showBackendContent(host, snackbar, Campaign()))
    }
    func testKnownElementsDoNotModelTextSizeOrVisibility() throws {
        for elements in [[["type": "itemsContainer"]], [["type": "spacer"]], [["type": "text", "text": ""]],
                         [["type": "image"]], [["type": "text", "text": "Hidden", "visibleWhen": ["attributeName": "show", "operator": "equal", "value": "yes"]]]] {
            XCTAssertTrue(try decode(elements).canRenderInApp())
        }
    }
    func testPreparationMayPopulateAnEmptyStep() async throws {
        let fixture = TemporarySDKFixture(); let prepared = expectation(description: "Empty step reaches preparation")
        let sdk = fixture.initialize(GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil,
            inAppPreparation: InAppPreparation { _, _ in prepared.fulfill(); return nil },
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json"))))
        let host = UIViewController(); let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
        let source = try decode([["type": "text", "text": "source"]], method: "snackbar", template: "snackbar-1")
        let target = CampaignContent(contentId: "step", deliveryMethod: .modal, contentType: "native", step: 1)
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "A", experienceId: "e", variationId: "v", decisionId: "d", contents: [source,target])])
        sdk.onClickHandler(onClickModel: OnClickModel(action: .openStep, step: 1), content: source, campaign: campaign, viewController: host)
        await fulfillment(of: [prepared], timeout: 2)
    }
    func testProductFilterCannotLeaveAnEmptyFullScreen() throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize(GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
            productViewBuilder: nil, productFilter: { _ in false }, uiSettings: nil,
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json"))))
        let json = #"{"contentId":"p","deliveryMethod":"fullScreen","contentType":"native","variables":{"elements":[{"type":"productsContainer"}]},"products":{"strategyId":"s","fallback":false,"slots":[{"item":{"sku":"a"},"fallback":false,"strId":1}]}}"#
        let content = try JSONDecoder().decode(CampaignContent.self, from: Data(json.utf8))
        XCTAssertEqual(content.products?.slots?.count, 0)
        let host = UIViewController(); let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
        XCTAssertFalse(sdk.showBackendContent(host, content, Campaign()))
    }
    func testCurrentFormStateAndMixedElementsRemainRenderable() throws {
        let fixture = TemporarySDKFixture(); let sdk = fixture.initialize()
        let session = FormSession(); session.setValue(.string("yes"), for: "show")
        let content = try decode([["type": "spacer"], ["type": "productsContainer"],
            ["type": "text", "text": "Visible", "visibleWhen": ["attributeName": "show", "operator": "equal", "value": "yes"]]])
        let host = UIViewController(); let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
        XCTAssertTrue(sdk.showBackendContent(host, content, Campaign(), formSession: session))
    }
    func testCloseOnClickSurvivesPreparationRejectionAndLock() async throws {
        for reason in ["nil", "lock", "revision"] {
            let fixture = TemporarySDKFixture(); let entered = expectation(description: "preparing")
            var resume: ((CampaignContent?) -> Void)?
            let sdk = fixture.initialize(GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
                productViewBuilder: nil, productFilter: nil, uiSettings: nil,
                inAppPreparation: InAppPreparation { _, _ in
                    await withCheckedContinuation { continuation in resume = { continuation.resume(returning: $0) }; entered.fulfill() }
                }, visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json"))))
            let host = UIViewController(); let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = host; window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
            let source = try decode([["type": "text", "text": "source"]], method: "snackbar", template: "snackbar-1")
            let target = CampaignContent(contentId: "step", deliveryMethod: .modal, contentType: "native", step: 1, variables: source.variables)
            let campaign = Campaign(payload: [CampaignVariation(campaignId: "A", experienceId: "e", variationId: "v", decisionId: "d", contents: [source,target])])
            var closes = 0
            sdk.onClickHandler(onClickModel: OnClickModel(action: .openStep, step: 1), content: source, campaign: campaign, viewController: host, dismissCallback: { closes += 1 })
            await fulfillment(of: [entered], timeout: 2)
            if reason == "lock" { sdk.lockPresentation() }
            if reason == "revision" { sdk.setUser(userId: "new", sessionId: "s") }
            resume?(reason == "nil" ? nil : target)
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(closes, 1, reason)
        }
    }
}
