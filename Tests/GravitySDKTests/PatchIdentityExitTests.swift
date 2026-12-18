import XCTest
import SwiftUI
@testable import GravitySDK
@MainActor final class PatchIdentityExitTests: XCTestCase {
    func testStaleFullScreenCanStillExit() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let w = UIWindow(frame: UIScreen.main.bounds)
        let h = UIViewController()
        w.rootViewController = h
        w.makeKeyAndVisible()
        defer { h.dismiss(animated:false); w.isHidden = true; w.rootViewController = nil; withExtendedLifetime(fixture){} }
        let action = OnClickModel(action:.openStep,step:1,closeOnClick:true)
        let a = CampaignContent(contentId:"A",deliveryMethod:.fullScreen,contentType:"native",step:nil,variables:Variables(elements:[Element(type:.button,text:"continue",onClick:action)]))
        let b = CampaignContent(contentId:"B",deliveryMethod:.modal,contentType:"native",step:1,variables:Variables(elements:[Element(type:.text,text:"B")]))
        let campaign = Campaign(payload:[CampaignVariation(campaignId:"A",experienceId:"e",variationId:"v",decisionId:"d",contents:[a,b])])
        XCTAssertTrue(sdk.showBackendContent(h,a,campaign))
        let view = try XCTUnwrap(h.presentedViewController as? UIHostingController<GravityFullScreenContent>)
        let root = view.rootView
        let presentation = try XCTUnwrap(root.formOpening?.presentation)
        XCTAssertTrue(presentation.isOpen)
        sdk.setUser(userId:"other",sessionId:"session")
        XCTAssertFalse(root.impressionSession.isValid)
        root.onClickCallback(action)
        try await Task.sleep(nanoseconds:300_000_000)
        XCTAssertFalse(presentation.isOpen,"non-form full screen remains open with its sole exit disabled")
    }
}
