import XCTest
import SwiftUI
import UIKit
@testable import GravitySDK

final class AutomaticModalExclusionTests: XCTestCase {
    private func content(_ id: String, _ method: DeliveryMethod) -> CampaignContent {
        CampaignContent(contentId: id, templateSystemName: method == .snackBar ? .snackbar1 : nil,
            deliveryMethod: method, contentType: "native", step: nil,
            variables: Variables(frameUI: FrameUI(container: Container()), elements: [Element(type: .text, text: id)]))
    }

    @MainActor func testAutomaticPresentationCannotUseAnOpenSDKModalAsTopController() async throws {
        for method in [DeliveryMethod.modal, .bottomSheet, .fullScreen] {
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize()
            // getTopViewController returns this SDK host on a repeated event with no explicit root.
            let top = InAppHostingController(rootView: Text("Already shown"))
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = top; window.makeKeyAndVisible()
            defer { top.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
            let open = sdk.registerInApp(content("first", method), Campaign(), performDismiss: { $0(true) })
            let request = sdk.presentationGate.beginRequest(location: "/same", newScreen: false)
            let reservation = try XCTUnwrap(sdk.presentationGate.reserve(campaignId: "second", request: request))
            let shown = await sdk.prepareAndShowBackendContent(top, content("second", .modal), Campaign(),
                revision: sdk.currentPresentationRevision, reservation: reservation)
            XCTAssertFalse(shown, "\(method)")
            XCTAssertNil(top.presentedViewController, "\(method)")
            withExtendedLifetime(open) {}
        }
    }

    @MainActor func testSnackbarDoesNotBlockAutomaticModalButAnyInAppBlocksSnackbar() async throws {
        for existing in [DeliveryMethod.snackBar, .modal] {
            for next in [DeliveryMethod.modal, .snackBar] {
                let fixture = TemporarySDKFixture()
                let sdk = fixture.initialize()
                let host = UIViewController()
                let window = UIWindow(frame: UIScreen.main.bounds)
                window.rootViewController = host; window.makeKeyAndVisible()
                defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
                let open = sdk.registerInApp(content("first", existing), Campaign(), performDismiss: { $0(true) })
                let request = sdk.presentationGate.beginRequest(location: "/same", newScreen: false)
                let reservation = try XCTUnwrap(sdk.presentationGate.reserve(campaignId: "second", request: request))
                let shown = await sdk.prepareAndShowBackendContent(host, content("second", next), Campaign(),
                    revision: sdk.currentPresentationRevision, reservation: reservation)
                XCTAssertEqual(shown, existing == .snackBar && next == .modal, "\(existing) -> \(next)")
                withExtendedLifetime(open) {}
            }
        }
    }

    @MainActor func testAnchoredAutomaticPresentationCannotOpenOverSDKModalHost() async throws {
        for method in [DeliveryMethod.modal, .bottomSheet, .fullScreen] {
            let fixture = TemporarySDKFixture()
            let server = try RecordingServer(); try await server.start()
            let sdk = fixture.initialize(proxyUrl: server.url)
            sdk.setUser(userId: "local", sessionId: "session")
            let selector = "host-" + UUID().uuidString
            server.setResponseHandler { _ in .init(json: ["data": [["selector": selector, "payload": [[
                "campaignId": "second", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [[
                    "contentId": "second", "deliveryMethod": "modal", "contentType": "native",
                    "variables": ["elements": [["type": "text", "text": "Second"]]]
                ]]]]]]]) }
            let top = InAppHostingController(rootView: Text("Already shown"))
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = top; window.makeKeyAndVisible()
            defer { top.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; server.stop(); withExtendedLifetime(fixture) {} }
            let open = sdk.registerInApp(content("first", method), Campaign(), performDismiss: { $0(true) })
            await sdk.fetchAnchorContent(selector: selector, viewController: top)
            XCTAssertNil(top.presentedViewController, "\(method)")
            withExtendedLifetime(open) {}
        }
    }
}
