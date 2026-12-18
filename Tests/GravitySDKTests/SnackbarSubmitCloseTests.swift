import XCTest
import SwiftUI
import UIKit
@testable import GravitySDK

final class SnackbarSubmitCloseTests: XCTestCase {
    @MainActor func testUnknownActionClosesEveryWindowOnceWithoutUnknownTracking() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        for method: DeliveryMethod in [.modal, .bottomSheet, .fullScreen, .snackBar, .tooltip] {
            server.reset()
            let content = CampaignContent(contentId: "unknown", deliveryMethod: method, contentType: "native", step: nil,
                variables: Variables(onClose: ContentActionModel(action: .close)),
                events: [Event(type: .close, urls: [server.url + "/close"]),
                         Event(type: .unknown("future"), urls: [server.url + "/unknown"])])
            var dismissals = 0
            let presentation = sdk.registerInApp(content, Campaign(), performDismiss: { dismissals += 1; $0(true) })
            for _ in 0..<2 {
                sdk.onClickHandler(onClickModel: OnClickModel(action: .unknown("future")), content: content,
                    campaign: Campaign(), viewController: UIViewController(), closeTrackedOnDismiss: true,
                    dismissCallback: { presentation.close() })
            }
            _ = await server.waitFor(3, timeout: 0.3)
            XCTAssertEqual(dismissals, 1, "\(method)")
            XCTAssertEqual(server.recorded.map(\.path), ["/close"], "\(method)")
        }
    }

    @MainActor func testTapsDuringWindowClosingAreIgnored() async throws {
        for method: DeliveryMethod in [.modal, .bottomSheet, .fullScreen] {
            var copies = 0
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize(callback: { if $0 is CopyEvent { copies += 1 } })
            let content = CampaignContent(contentId: "closing", deliveryMethod: method, contentType: "native", step: nil,
                variables: Variables(elements: [Element(type: .text, text: "Closing")]))
            let host = UIViewController()
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = host; window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
            XCTAssertTrue(sdk.showBackendContent(host, content, Campaign()))
            try await Task.sleep(nanoseconds: 400_000_000)
            let controller = try XCTUnwrap(host.presentedViewController)
            let tap: (OnClickModel) -> Void
            if let view = controller as? UIHostingController<GravityModalContent> { tap = view.rootView.onClickCallback }
            else if let view = controller as? UIHostingController<GravityFullScreenContent> { tap = view.rootView.onClickCallback }
            else if let view = controller as? UIHostingController<GravityBottomSheetContent> { tap = view.rootView.onClickCallback }
            else { XCTFail("Unexpected host for \(method)"); continue }
            tap(OnClickModel(action: .unknown("future")))
            tap(OnClickModel(action: .copy, copyData: "late", closeOnClick: false))
            try await Task.sleep(nanoseconds: 30_000_000)
            XCTAssertEqual(copies, 0, "\(method)")
            try await Task.sleep(nanoseconds: 400_000_000)
        }
    }

    @MainActor func testSubmitClosesOnlyWhenRequestedWithoutSubmitTracking() async throws {
        for raw in [#"{"action":"submit_form","event":{"type":"f","name":"f"},"default":{"do":[{"effect":"close"}]},"closeOnClick":true}"#,
                    #"{"action":"submit_form","event":{"type":"f","name":"f"},"default":{"do":[{"effect":"close"}]},"closeOnClick":false}"#,
                    #"{"action":"submit_form","closeOnClick":true}"#] {
            let fixture = TemporarySDKFixture()
            let sdk = fixture.initialize()
            let server = try RecordingServer(); try await server.start()
            defer { server.stop(); withExtendedLifetime(fixture) {} }
            let action = try FormDecoding.decode(OnClickModel.self, from: Data(raw.utf8))
            let content = CampaignContent(contentId: "submit", deliveryMethod: .snackBar, contentType: "native", step: nil,
                variables: Variables(onClose: ContentActionModel(action: .close)),
                events: [Event(type: .close, urls: [server.url + "/close"]),
                         Event(type: .submitForm, urls: [server.url + "/submit"])])
            var closes = 0
            let presentation = sdk.registerInApp(content, Campaign(), performDismiss: { $0(true); closes += 1 })
            sdk.onClickHandler(onClickModel: action, content: content, campaign: Campaign(),
                viewController: UIViewController(), closeTrackedOnDismiss: true,
                dismissCallback: { presentation.close() })
            _ = await server.waitFor(1, timeout: 0.3)
            XCTAssertEqual(closes, action.closeOnClick ? 1 : 0)
            XCTAssertEqual(server.recorded.map(\.path), action.closeOnClick ? ["/close"] : [])
        }
    }

    @MainActor func testSnackbarSubmitButtonIsEnabled() throws {
        let element = try FormDecoding.decode(Element.self, from: Data(#"{"type":"button","text":"Submit","onClick":{"action":"submit_form","event":{"type":"f","name":"f"},"default":{"do":[{"effect":"close"}]}}}"#.utf8))
        let content = CampaignContent(contentId: "button", templateSystemName: .snackbar2,
            deliveryMethod: .snackBar, contentType: "native", step: nil, variables: Variables(elements: [element]))
        let view = GravitySnackbarContent(content: content, campaign: Campaign(),
            impressionSession: ModalImpressionSession(confirm: { true }, release: {}), dismissalTimer: SnackbarTimer(),
            onClickCallback: { _ in }, onDismiss: {})
        // Inspect the actual button supplied to SwiftUI, including its enabled input.
        func button(in value: Any, depth: Int = 0) -> GravityButton? {
            if let button = value as? GravityButton { return button }
            guard depth < 30 else { return nil }
            for child in Mirror(reflecting: value).children {
                if let found = button(in: child.value, depth: depth + 1) { return found }
            }
            return nil
        }
        let rendered = view.elementsContentView2()
        XCTAssertTrue(try XCTUnwrap(button(in: rendered)).enabled)
    }
}
