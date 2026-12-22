import XCTest
import SwiftUI
import NetworkTestGuard
@testable import GravitySDK

@MainActor final class PatchPresentationReviewTests: XCTestCase {
    let page = PageContext(type: .other, data: [], location: "/probe")
    func window() -> (UIWindow,UIViewController) {
        _ = GravityTestNetworkGuard.violations()
        let w = UIWindow(frame: UIScreen.main.bounds)
        let host = UIViewController()
        w.rootViewController = host
        w.makeKeyAndVisible()
        return (w,host)
    }

    func snack(_ id: String, step: Int? = nil) -> CampaignContent {
        CampaignContent(contentId: id, templateSystemName: .snackbar1, deliveryMethod: .snackBar, contentType: "native", step: step, variables: Variables(frameUI: FrameUI(container: Container()), elements: [Element(type: .text, text: id)]))
    }

    func campaign(_ contents: [CampaignContent]) -> Campaign {
        Campaign(payload: [CampaignVariation(campaignId:"A",experienceId:"e",variationId:"v",decisionId:"d",contents:contents)])
    }

    func testDoubleStep() async throws {
        let f = TemporarySDKFixture()
        let sdk = f.initialize()
        let (w,h) = window()
        defer { w.isHidden = true; w.rootViewController = nil; withExtendedLifetime(f){} }
        let a = snack("a")
        XCTAssertTrue(sdk.showBackendContent(h,a,campaign([a,snack("b",step:1)])))
        let view = try XCTUnwrap(h.children.first as? UIHostingController<GravitySnackbarContent>)
        for _ in 0..<2 { view.rootView.onClickCallback(OnClickModel(action:.openStep,step:1,closeOnClick:true)) }
        try await Task.sleep(nanoseconds:300_000_000)
        XCTAssertEqual(h.children.compactMap{ ($0 as? UIHostingController<GravitySnackbarContent>)?.rootView.content.contentId },["b"])
    }

    func testOpenStepAfterExplicitDismissal() async throws {
        let f = TemporarySDKFixture()
        let entered = expectation(description:"step in flight")
        let sdk = f.initialize(GravitySDK(apiKey:f.apiKey, section:f.section, gravityEventCallback:nil,productViewBuilder:nil,productFilter:nil,uiSettings:nil, inAppPreparation:InAppPreparation{ c,_ in entered.fulfill(); try await Task.sleep(nanoseconds:400_000_000); return c }, visibleImpressionStore:VisibleImpressionStore(fileURL:f.root.appendingPathComponent("file"))))
        let (w,h) = window()
        defer { w.isHidden = true; w.rootViewController = nil; withExtendedLifetime(f){} }
        let a = snack("a")
        XCTAssertTrue(sdk.showBackendContent(h,a,campaign([a,snack("b",step:1)])))
        let view = try XCTUnwrap(h.children.first as? UIHostingController<GravitySnackbarContent>)
        view.rootView.onClickCallback(OnClickModel(action:.openStep,step:1,closeOnClick:true))
        await fulfillment(of:[entered],timeout:2)
        let removed = await withCheckedContinuation { c in sdk.dismissInApp(contentId:"a"){ c.resume(returning:$0) } }
        _ = removed
        try await Task.sleep(nanoseconds:600_000_000)
        if removed { XCTAssertTrue(h.children.isEmpty, "step appeared after explicit dismissal") }
    }

    func testStepOpensWhenItsSnackbarExpiresDuringPreparation() async throws {
        for closeOnClick in [true, false] {
            let f = TemporarySDKFixture()
            let sdk = f.initialize(GravitySDK(apiKey:f.apiKey, section:f.section, gravityEventCallback:nil,productViewBuilder:nil,productFilter:nil,uiSettings:nil, inAppPreparation:InAppPreparation{ c,_ in if c.contentId == "b" { try await Task.sleep(nanoseconds:2_000_000_000) }; return c }, visibleImpressionStore:VisibleImpressionStore(fileURL:f.root.appendingPathComponent("file"))))
            let (w,h) = window()
            defer { w.isHidden = true; w.rootViewController = nil; withExtendedLifetime(f){} }
            let a = try JSONDecoder().decode(CampaignContent.self, from: Data(#"{"contentId":"a","templateSystemName":"snackbar-1","deliveryMethod":"snackbar","contentType":"native","variables":{"frameUI":{"container":{"style":{}},"params":{"duration":1}},"elements":[{"type":"text","text":"a"}]}}"#.utf8))
            XCTAssertTrue(sdk.showBackendContent(h,a,campaign([a,snack("b",step:1)])))
            let view = try XCTUnwrap(h.children.first as? UIHostingController<GravitySnackbarContent>)
            view.rootView.onClickCallback(OnClickModel(action:.openStep,step:1,closeOnClick:closeOnClick))
            try await Task.sleep(nanoseconds:1_600_000_000)
            XCTAssertTrue(h.children.isEmpty, "the first snackbar has expired")
            try await Task.sleep(nanoseconds:900_000_000)
            XCTAssertEqual(h.children.compactMap{ ($0 as? UIHostingController<GravitySnackbarContent>)?.rootView.content.contentId },["b"], "closeOnClick=\(closeOnClick)")
        }
    }

    func testStepOpensWhenItsTooltipExpiresDuringPreparation() async throws {
        for closeOnClick in [true, false] {
            for closedByUser in [false, true] {
                let f = TemporarySDKFixture()
                let sdk = f.initialize(GravitySDK(apiKey: f.apiKey, section: f.section, gravityEventCallback: nil, productViewBuilder: nil, productFilter: nil, uiSettings: nil, inAppPreparation: InAppPreparation { c, _ in
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    return c
                }, visibleImpressionStore: VisibleImpressionStore(fileURL: f.root.appendingPathComponent("file"))))
                let (w, h) = window()
                defer { w.isHidden = true; w.rootViewController = nil; withExtendedLifetime(f) {} }
                let anchor = GravityAnchorView(selector: "tooltip-step")
                anchor.frame = CGRect(x: 180, y: 300, width: 40, height: 40)
                h.view.addSubview(anchor)
                defer { anchor.removeFromSuperview() }
                let variables = try JSONDecoder().decode(Variables.self, from: Data(#"{"tooltipConfig":{"autoDismissSeconds":0.3},"frameUI":{"container":{"style":{}}},"elements":[{"type":"text","text":"a"}]}"#.utf8))
                let source = CampaignContent(contentId: "a", deliveryMethod: .tooltip, contentType: "native", step: nil, variables: variables)
                let steps = campaign([source, snack("b", step: 1)])
                let impression = sdk.makeModalImpressionSession(source, steps)
                let tooltip = GravityTooltipPresentation(sdk: sdk, host: h,
                    anchor: try XCTUnwrap(GravityAnchorRegistry.shared.registration(selector: anchor.selector)),
                    content: source, campaign: steps, pageContext: page, valid: { true }, impressionSession: impression,
                    visibleFrame: { _, _ in true }, didRemove: { _ in })
                XCTAssertTrue(tooltip.attach())
                sdk.onClickHandler(onClickModel: OnClickModel(action: .openStep, step: 1, closeOnClick: closeOnClick), content: source,
                    campaign: steps, viewController: h, impressionSession: impression, sourcePresentation: tooltip.presentation,
                    closeTrackedOnDismiss: true, dismissCallback: { tooltip.close() })
                if closedByUser { tooltip.outsideTap(at: .zero); XCTAssertFalse(tooltip.presentation.isOpen) }
                try await Task.sleep(nanoseconds: 700_000_000)
                XCTAssertFalse(tooltip.presentation.isOpen, "the tooltip has expired")
                try await Task.sleep(nanoseconds: 700_000_000)
                XCTAssertEqual(h.children.compactMap { ($0 as? UIHostingController<GravitySnackbarContent>)?.rootView.content.contentId },
                    closedByUser ? [] : ["b"], "closeOnClick=\(closeOnClick) closedByUser=\(closedByUser)")
            }
        }
    }

    func testUnusableStep() async throws {
        let f = TemporarySDKFixture()
        let sdk = f.initialize()
        let (w,h) = window()
        defer { w.isHidden = true; w.rootViewController = nil; withExtendedLifetime(f){} }
        let a = snack("a")
        let unusable = CampaignContent(contentId:"b",deliveryMethod:.snackBar,contentType:"native",step:1,variables:Variables(elements:[Element(type:.text,text:"no frame")]))
        XCTAssertTrue(sdk.showBackendContent(h,a,campaign([a,unusable])))
        let view = try XCTUnwrap(h.children.first as? UIHostingController<GravitySnackbarContent>)
        view.rootView.onClickCallback(OnClickModel(action:.openStep,step:1,closeOnClick:true))
        try await Task.sleep(nanoseconds:300_000_000)
        XCTAssertTrue(h.children.isEmpty)
    }

    func testNoProducts() async throws {
        let f = TemporarySDKFixture()
        let sdk = f.initialize()
        let (w,h) = window()
        defer { h.dismiss(animated:false); w.isHidden = true; w.rootViewController = nil; withExtendedLifetime(f){} }
        let a = CampaignContent(contentId:"a",deliveryMethod:.fullScreen,contentType:"native",step:nil,variables:Variables(elements:[Element(type:.productsContainer)]))
        XCTAssertFalse(sdk.showBackendContent(h,a,campaign([a])))
        XCTAssertNil(h.presentedViewController)
    }
}
