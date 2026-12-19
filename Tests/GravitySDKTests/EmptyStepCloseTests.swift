import XCTest
import UIKit
@testable import GravitySDK

@MainActor final class EmptyStepCloseTests: XCTestCase {
    private func check(_ method: DeliveryMethod, submit: Bool = false) async throws {
        for scenario in ["empty", "prepared", "unsupported", "missing"] {
            for close in [true, false] {
                for form in (submit ? [true] : [false, true]) {
                    let fixture = TemporarySDKFixture()
                    let closed = TestRequestRecorder<String>()
                    let empty = CampaignContent(contentId: "target", deliveryMethod: method, contentType: "native", step: 1,
                        variables: Variables(elements: [Element(type: .productsContainer)]))
                    let sdk = fixture.initialize(GravitySDK(apiKey: fixture.apiKey, section: fixture.section,
                        gravityEventCallback: { if let e = $0 as? ContentCloseEvent { closed.append(e.content.contentId) } },
                        productViewBuilder: nil, productFilter: nil, uiSettings: nil,
                        inAppPreparation: scenario == "prepared" ? InAppPreparation { _, _ in empty } : nil,
                        visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json")),
                        formEventSchedule: { _ in }))
                    sdk.setUser(userId: "local", sessionId: "session")
                    let action = OnClickModel(action: .openStep, step: 1, closeOnClick: close)
                    let field = try FormDecoding.decode(Element.self, from: Data(#"{"type":"text-input","attributeName":"answer"}"#.utf8))
                    let source = CampaignContent(contentId: "source", deliveryMethod: method, contentType: "native", step: nil,
                        variables: Variables(frameUI: FrameUI(container: Container(), close: Close(onClick: action)),
                            elements: [Element(type: .text, text: "Source")] + (form ? [field] : [])))
                    let target = scenario == "empty" ? empty : CampaignContent(contentId: "target",
                        deliveryMethod: scenario == "unsupported" ? .inline : method, contentType: "native", step: 1,
                        variables: Variables(elements: [Element(type: .text, text: "Target")]))
                    let campaign = Campaign(payload: [CampaignVariation(campaignId: "c", experienceId: "e", variationId: "v",
                        decisionId: "d", contents: [source] + (scenario == "missing" ? [] : [target]))])
                    let host = UIViewController(), window = UIWindow(frame: UIScreen.main.bounds)
                    let outer = host
                    window.rootViewController = outer; window.makeKeyAndVisible()
                    try await Task.sleep(nanoseconds: 50_000_000)
                    defer { outer.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
                    let controller: UIViewController
                    let opening: FormOpening?
                    let click: (OnClickModel) -> Void
                    if submit {
                        XCTAssertTrue(sdk.showBackendContent(host, source, campaign))
                        controller = try XCTUnwrap(host.presentedViewController)
                        // The unhosted runner sets presentation ownership but does not mount its view.
                        window.addSubview(controller.view)
                        XCTAssertNotNil(controller.view.window)
                        if let view = controller as? InAppHostingController<GravityModalContent> {
                            opening = view.rootView.formOpening; click = view.rootView.onClickCallback
                        } else if let view = controller as? InAppHostingController<GravityBottomSheetContent> {
                            opening = view.rootView.formOpening; click = view.rootView.onClickCallback
                        } else {
                            let view = try XCTUnwrap(controller as? InAppHostingController<GravityFullScreenContent>)
                            opening = view.rootView.formOpening; click = view.rootView.onClickCallback
                        }
                    } else {
                        // UIKit dismissal animations cannot complete in this unhosted target.
                        // Mount an SDK child and exercise the same presentation/close composition.
                        controller = UIViewController()
                        host.addChild(controller); host.view.addSubview(controller.view); controller.didMove(toParent: host)
                        let owner = FormOpening(session: FormSession(hasFormElements: form), content: source, binding: source, campaign: campaign)
                        opening = owner
                        let presentation = InAppPresentation(performDismiss: { completion in
                            controller.willMove(toParent: nil); controller.view.removeFromSuperview(); controller.removeFromParent()
                            completion(true)
                        }, didDismiss: { success in
                            if success { ContentEventService.instance.sendContentClosed(source, campaign) }
                        })
                        owner.presentation = presentation
                        click = { model in
                            guard presentation.isOpen else { return }
                            sdk.onClickHandler(onClickModel: model, content: source, campaign: campaign, viewController: host,
                                sourcePresentation: presentation, formOpening: owner, dismissCallback: { presentation.close() })
                        }
                    }
                    opening?.session.setValue(.string("kept"), for: "answer")
                    try await Task.sleep(nanoseconds: 50_000_000)
                    opening?.appeared = true
                    opening?.impression?.confirmFrame(isActive: true)
                    if submit {
                        let payload = #"{"action":"submit_form","event":{"type":"form","name":"form"},"default":{"do":[{"effect":"open_step","step":1}]}}"#
                        let parsed = try FormDecoding.decode(OnClickModel.self, from: Data(payload.utf8))
                        await sdk.submitForm(try XCTUnwrap(parsed.formAction), opening: try XCTUnwrap(opening))
                    } else {
                        click(try XCTUnwrap(source.variables?.frameUI?.close?.onClick))
                        click(action) // A repeated button/cross callback must not duplicate close.
                    }
                    try await Task.sleep(nanoseconds: 50_000_000)
                    let shouldClose = close && !submit
                    XCTAssertEqual(submit ? host.presentedViewController == nil : controller.parent == nil, shouldClose, "\(method), \(scenario), form=\(form), close=\(close)")
                    XCTAssertEqual(closed.values, shouldClose ? ["source"] : [])
                    XCTAssertNil(host.presentingViewController)
                    XCTAssertTrue(window.rootViewController === outer)
                    if submit {
                        XCTAssertEqual(opening?.session.state["answer"], .string("kept"))
                        XCTAssertEqual(opening?.session.state["submitted"], .string("true"))
                        XCTAssertFalse(opening?.session.isFinished ?? true)
                    }
                    host.dismiss(animated: false)
                }
            }
        }
    }
    func testModalOrdinaryClicks() async throws { try await check(.modal) }
    func testSheetOrdinaryClicks() async throws { try await check(.bottomSheet) }
    func testFullScreenOrdinaryClicks() async throws { try await check(.fullScreen) }
    func testModalSubmitKeepsAnswers() async throws { try await check(.modal, submit: true) }
    func testSheetSubmitKeepsAnswers() async throws { try await check(.bottomSheet, submit: true) }
    func testFullScreenSubmitKeepsAnswers() async throws { try await check(.fullScreen, submit: true) }
}
