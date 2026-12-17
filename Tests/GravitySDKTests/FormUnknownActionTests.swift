import XCTest
import SwiftUI
import UIKit
@testable import GravitySDK

final class FormUnknownActionTests: XCTestCase {
    private let methods: [DeliveryMethod] = [.modal, .bottomSheet, .fullScreen]

    @MainActor private final class Harness {
        final class Counts { var submits = 0; var closes = 0 }
        let counts: Counts
        let fixture = TemporarySDKFixture()
        let sdk: GravitySDK
        var window = UIWindow(frame: UIScreen.main.bounds)
        var host = UIViewController()
        let campaign: Campaign
        var closes: Int { get { counts.closes } set { counts.closes = newValue } }
        var opening: FormOpening!
        var tap: ((OnClickModel) -> Void)!
        var presentation: InAppPresentation?
        var canDismiss = true

        init(method: DeliveryMethod, closeURL: String? = nil) throws {
            let field = try FormDecoding.decode(Element.self, from: Data(#"{"type":"text-input","attributeName":"answer","required":true}"#.utf8))
            let contents = (0...5).map { (step: Int) in
                CampaignContent(contentId: "step-\(step)", deliveryMethod: method, contentType: "native", step: step,
                    variables: Variables(elements: [1, 3].contains(step) ? [field] : [Element(type: .text, text: "Next")],
                        onClose: ContentActionModel(action: .close)),
                    events: closeURL.map { [Event(type: .close, urls: [$0 + "/close"]),
                        Event(type: .unknown("future"), urls: [$0 + "/unknown"])] })
            }
            campaign = Campaign(payload: [CampaignVariation(campaignId: "c", experienceId: "e", variationId: "v", decisionId: "d", contents: contents)])
            let counts = Counts()
            self.counts = counts
            sdk = GravitySDK(apiKey: "test", section: "test", gravityEventCallback: { if $0 is ContentCloseEvent { counts.closes += 1 } }, productViewBuilder: nil,
                productFilter: nil, uiSettings: nil,
                visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json")),
                formEventSchedule: { _ in counts.submits += 1 })
            fixture.initialize(sdk)
            window.rootViewController = host
            window.makeKeyAndVisible()
        }

        func show() async throws {
            XCTAssertTrue(sdk.showBackendContent(host, campaign.payload[0].contents[0], campaign))
            try await settle()
        }

        func settle() async throws {
            try await Task.sleep(nanoseconds: 30_000_000)
            let controller = try XCTUnwrap(host.presentedViewController)
            if let view = controller as? UIHostingController<GravityModalContent> {
                opening = view.rootView.formOpening; tap = view.rootView.onClickCallback
            } else if let view = controller as? UIHostingController<GravityBottomSheetContent> {
                opening = view.rootView.formOpening; tap = view.rootView.onClickCallback
            } else if let view = controller as? UIHostingController<GravityFullScreenContent> {
                opening = view.rootView.formOpening; tap = view.rootView.onClickCallback
            } else { XCTFail("Unexpected host"); return }
            // Unhosted package tests can leave UIKit's presentation pending.
            if controller.view.window == nil { window.addSubview(controller.view) }
            opening.appeared = true
            let current = opening!
            presentation = sdk.registerInApp(current.content, campaign, formOpening: current,
                canDismiss: { [weak self] in self?.canDismiss == true }) { [weak self] complete in
                self?.window.isHidden = true
                self?.window.rootViewController = nil
                complete(true)
            }
            current.presentation = presentation
            let presentation = presentation!
            tap = { [self] action in
                guard presentation.isOpen else { return }
                sdk.onClickHandler(onClickModel: action, content: current.content, campaign: campaign,
                    viewController: host, formOpening: current, dismissCallback: { presentation.close() })
            }
        }

        func step(_ number: Int) async throws {
            // Drive an ordinary transition without depending on the unhosted
            // test runner's UIApplication foreground state.
            let source = opening!
            let token = try XCTUnwrap(source.session.beginTransition(owner: source.id))
            source.silence()
            window.isHidden = true
            window.rootViewController = nil
            window = UIWindow(frame: UIScreen.main.bounds)
            host = UIViewController()
            window.rootViewController = host
            window.makeKeyAndVisible()
            let target = campaign.payload[0].contents[number]
            let destination = UUID()
            XCTAssertTrue(sdk.showBackendContent(host, target, campaign, formSession: source.session, formOwner: destination))
            XCTAssertTrue(source.session.completeTransition(token, destination: destination))
            try await settle()
            XCTAssertEqual(opening.content.step, number)
        }

        func submit(next: Int?) async throws {
            // Successful submissions use none followed by a controlled step
            // transition here; hosted tests cover real open_step effects.
            let effect: [String: Any] = next == 99 ? ["effect": "open_step", "step": 99] : ["effect": "none"]
            let action = try FormDecoding.decode(FormAction.self, from: JSONSerialization.data(withJSONObject: [
                "event": ["type": "survey", "name": "Survey"], "default": ["do": [effect]],
            ]))
            await sdk.submitForm(action, opening: opening)
            if let next, next != 99, opening.session.state["submitted"] != nil { try await step(next) }
        }

        func unknown(close: Bool = true) {
            tap(OnClickModel(action: .unknown("future"), closeOnClick: close))
        }

        func assertProtected(file: StaticString = #filePath, line: UInt = #line) async throws {
            let controller = opening.controller
            let answers = opening.session.state
            unknown(close: false)
            unknown()
            try await Task.sleep(nanoseconds: 350_000_000)
            XCTAssertTrue(opening.controller === controller && window.rootViewController != nil, file: file, line: line)
            XCTAssertEqual(opening.session.state, answers, file: file, line: line)
            XCTAssertFalse(opening.session.isFinished, file: file, line: line)
            XCTAssertEqual(closes, 0, file: file, line: line)
        }

        func cleanup() {
            opening?.silence()
            tap = nil
            presentation = nil
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    @MainActor func testBeforeSubmitProtectsInputFreeStepsBeforeBetweenAndAfterInputs() async throws {
        for method in methods {
            let harness = try Harness(method: method)
            defer { harness.cleanup() }
            try await harness.show()
            for step in 0...4 {
                if step > 0 { try await harness.step(step) }
                harness.opening.session.setValue(.string("retained"), for: "answer")
                try await harness.assertProtected()
            }
        }
    }

    @MainActor func testAcceptedSubmitAllowsOneThankYouCloseAndFreshShowingIsProtected() async throws {
        let server = try RecordingServer(); try await server.start()
        defer { server.stop() }
        for method in methods {
            server.reset()
            let harness = try Harness(method: method, closeURL: server.url)
            defer { harness.cleanup() }
            try await harness.show()
            try await harness.step(1)
            harness.opening.session.setValue(.string("accepted"), for: "answer")
            try await harness.submit(next: 2)
            XCTAssertEqual(harness.opening.content.step, 2)
            XCTAssertEqual(harness.counts.submits, 1)
            harness.unknown(close: false)
            XCTAssertTrue(harness.opening.presentation?.isOpen == true)
            harness.canDismiss = false
            harness.unknown()
            XCTAssertFalse(harness.opening.session.isFinished)
            XCTAssertTrue(harness.opening.presentation?.isOpen == true)
            harness.canDismiss = true
            harness.unknown()
            harness.unknown()
            try await Task.sleep(nanoseconds: 450_000_000)
            XCTAssertNil(harness.window.rootViewController)
            XCTAssertEqual(harness.closes, 1)
            XCTAssertEqual(harness.opening.session.finishReason, .submitted)
            XCTAssertEqual(harness.counts.submits, 1)
            _ = await server.waitFor(2, timeout: 0.2)
            XCTAssertEqual(server.recorded.map(\.path), ["/close"])
            harness.window = UIWindow(frame: UIScreen.main.bounds)
            harness.host = UIViewController()
            harness.window.rootViewController = harness.host
            harness.window.makeKeyAndVisible()
            try await harness.show()
            XCTAssertTrue(harness.opening.session.state.isEmpty)
            harness.closes = 0
            try await harness.assertProtected()
        }
    }

    @MainActor func testSecondFormRestoresProtectionThroughFollowingInputFreeSteps() async throws {
        for method in methods {
            let harness = try Harness(method: method)
            defer { harness.cleanup() }
            try await harness.show()
            try await harness.step(1)
            harness.opening.session.setValue(.string("first"), for: "answer")
            try await harness.submit(next: 2)
            try await harness.step(3)
            try await harness.assertProtected()
            try await harness.step(4)
            try await harness.assertProtected()
            try await harness.step(3)
            try await harness.submit(next: 5)
            harness.unknown()
            try await Task.sleep(nanoseconds: 450_000_000)
            XCTAssertNil(harness.window.rootViewController)
            XCTAssertEqual(harness.closes, 1)
        }
    }

    @MainActor func testInvalidAndFailedStepSubmitsKeepProtectionAndAnswers() async throws {
        for method in methods {
            let harness = try Harness(method: method)
            defer { harness.cleanup() }
            try await harness.show()
            try await harness.step(1)
            try await harness.submit(next: 2)
            XCTAssertEqual(harness.opening.content.step, 1)
            XCTAssertNil(harness.opening.session.state["submitted"])
            try await harness.step(2)
            try await harness.assertProtected()
            try await harness.step(1)
            harness.opening.session.setValue(.string("editable"), for: "answer")
            try await harness.submit(next: 99)
            XCTAssertEqual(harness.opening.content.step, 1)
            harness.opening.session.setValue(.string("still editable"), for: "answer")
            try await harness.step(2)
            try await harness.assertProtected()
        }
    }

    @MainActor func testNoneSubmissionKeepsProtectionOnInputsAndLaterEditsRestoreProtection() async throws {
        for method in methods {
            for edit in [false, true] {
                let harness = try Harness(method: method)
                defer { harness.cleanup() }
                try await harness.show()
                try await harness.step(1)
                harness.opening.session.setValue(.string("sent"), for: "answer")
                try await harness.submit(next: nil)
                try await harness.assertProtected()
                harness.opening.session.setValue(.string(edit ? "unsent" : "sent"), for: "answer")
                try await harness.step(2)
                if edit {
                    try await harness.assertProtected()
                    try await harness.step(1)
                    try await harness.submit(next: nil)
                    try await harness.step(2)
                }
                harness.unknown()
                XCTAssertNil(harness.window.rootViewController)
                XCTAssertEqual(harness.counts.submits, edit ? 2 : 1)
                XCTAssertEqual(harness.opening.session.finishReason, .submitted)
            }
        }
    }
}
