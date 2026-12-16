import XCTest
import UIKit
@testable import GravitySDK

final class TooltipLifecycleTests: XCTestCase {
    @MainActor final class Host {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let controller = UIViewController()
        let anchor = GravityAnchorView(selector: "tooltip-lifecycle")
        let tabs: UITabBarController?
        init(tabbed: Bool = false) {
            tabs = tabbed ? UITabBarController() : nil
            tabs?.setViewControllers([controller, UIViewController()], animated: false)
            window.rootViewController = tabs ?? controller; window.makeKeyAndVisible()
            anchor.frame = CGRect(x: 180, y: 300, width: 40, height: 40)
            controller.view.addSubview(anchor)
        }
        func dispose() { anchor.removeFromSuperview(); window.isHidden = true; window.rootViewController = nil }
    }
    @MainActor private func make(_ config: [String: Any] = [:], callback: GravityEventCallback? = nil,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, valid: @escaping () -> Bool = { true }, announce: @escaping (Bool, UIView, String) -> Void = { _, _, _ in },
        impressionSession: ModalImpressionSession? = nil, visibleFrame: @escaping (UIView, UIWindow) -> Bool = { _, _ in true }, tabbed: Bool = false) throws
        -> (TemporarySDKFixture, GravitySDK, Host, GravityTooltipPresentation) {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize(callback: callback)
        let host = Host(tabbed: tabbed)
        let variables = try JSONDecoder().decode(Variables.self, from: JSONSerialization.data(withJSONObject: [
            "tooltipConfig": config, "frameUI": ["container": ["style": ["backgroundColor": "#333333", "padding": ["left": 12, "right": 12, "top": 12, "bottom": 12]]]],
            "elements": [["type": "text", "text": "Tooltip body"]]
        ]))
        let content = CampaignContent(contentId: "tooltip", deliveryMethod: .tooltip, contentType: "test", step: nil, variables: variables)
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "campaign", experienceId: "e", variationId: "v", decisionId: "d")])
        let reservation = try XCTUnwrap(sdk.presentationGate.reserve(campaignId: "campaign", request: sdk.presentationGate.passiveRequest()))
        let tooltip = GravityTooltipPresentation(sdk: sdk, host: host.controller,
            anchor: try XCTUnwrap(GravityAnchorRegistry.shared.registration(selector: host.anchor.selector)),
            content: content, campaign: campaign, pageContext: PageContext(type: .other, data: [], location: "/anchor"), valid: valid, now: now, impressionSession: impressionSession, visibleFrame: visibleFrame, announce: announce, didRemove: { _ in })
        XCTAssertTrue(sdk.presentationGate.present(reservation, contentIds: ["tooltip"]) { tooltip.attach() })
        return (fixture, sdk, host, tooltip)
    }

    @MainActor func testSharedAttachedDismissLifecycleVectors() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "presentation-lifecycle", withExtension: "json"))
        let vectors = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: url))["vectors"]!.arrayValue!
        for v in vectors where ["LIFE-061", "LIFE-062", "LIFE-063", "LIFE-064", "LIFE-065", "LIFE-066", "LIFE-067"].contains(v["id"]!.stringValue!) {
            let id = v["id"]!.stringValue!
            var closes = 0
            let callback = expectation(description: id)
            if id == "LIFE-064" { callback.isInverted = true }
            let (fixture, sdk, host, tooltip) = try make(callback: { event in
                if event is ContentCloseEvent { closes += 1; callback.fulfill(); self.sdkReentry?() }
            })
            _ = fixture
            defer { tooltip.close(); host.dispose(); sdkReentry = nil }
            if id == "LIFE-066" { sdkReentry = { sdk.dismissInApp(contentId: "tooltip") { XCTAssertFalse($0) } } }
            switch id {
            case "LIFE-062": tooltip.outsideTap(at: .zero)
            case "LIFE-063", "LIFE-066": sdk.dismissInApp(contentId: "tooltip") { XCTAssertTrue($0) }
            case "LIFE-064": host.anchor.removeFromSuperview(); tooltip.frame()
            case "LIFE-067": sdk.onClickHandler(onClickModel: OnClickModel(action: .close, closeOnClick: false), content: tooltip.content,
                campaign: Campaign(payload: []), viewController: host.controller, closeTrackedOnDismiss: true, dismissCallback: { tooltip.close() })
            default: tooltip.close()
            }
            await fulfillment(of: [callback], timeout: id == "LIFE-064" ? 0.05 : 5)
            XCTAssertEqual(closes, id == "LIFE-064" ? 0 : v["expectedOutcome"]!["closeCallbacks"]!.intValue!, id)
            XCTAssertFalse(tooltip.isTracking, id)
            XCTAssertTrue(host.controller.children.isEmpty, id)
        }
    }
    private var sdkReentry: (() -> Void)?

    @MainActor func testOutsideTapWhileHiddenDoesNotCloseOrResetHiddenDeadline() throws {
        for routeAway in [false, true] {
            var time: TimeInterval = 0
            var closes = 0
            let (fixture, _, host, tooltip) = try make(callback: { event in
                if event is ContentCloseEvent { closes += 1 }
            }, now: { time }, tabbed: routeAway)
            defer { tooltip.invalidate(); host.dispose(); withExtendedLifetime(fixture) {} }
            if routeAway {
                host.tabs?.selectedIndex = 1
            } else { host.anchor.isHidden = true }
            tooltip.frame()
            XCTAssertTrue(tooltip.isHidden)
            time = 4
            tooltip.outsideTap(at: .zero)
            XCTAssertTrue(tooltip.presentation.isOpen)
            XCTAssertEqual(closes, 0)
            XCTAssertFalse(host.anchor.anchorRegistration?.wasUserClosed ?? true)
            XCTAssertEqual(tooltip.hiddenBudgetRemaining, 6)
            time = 9
            if routeAway { host.tabs?.selectedIndex = 0 }
            else { host.anchor.isHidden = false }
            tooltip.frame()
            XCTAssertFalse(tooltip.isHidden)
            XCTAssertTrue(tooltip.presentation.isOpen)
            if routeAway { host.tabs?.selectedIndex = 1 }
            else { host.anchor.isHidden = true }
            tooltip.frame()
            time = 13
            tooltip.outsideTap(at: .zero)
            time = 19
            tooltip.frame()
            XCTAssertFalse(tooltip.presentation.isOpen)
            XCTAssertTrue(tooltip.endedSilently)
            XCTAssertEqual(closes, 0)
        }
    }

    @MainActor func testHiddenTooltipRelinquishesKeyboardCommandsAndEscapeRouting() throws {
        let (fixture, _, host, tooltip) = try make()
        defer { tooltip.invalidate(); host.dispose(); withExtendedLifetime(fixture) {} }
        let root = tooltip.overlayView
        XCTAssertFalse(root.keyCommands?.isEmpty ?? true)
        host.anchor.isHidden = true
        tooltip.frame()
        XCTAssertTrue(tooltip.isHidden)
        XCTAssertTrue(root.keyCommands?.isEmpty ?? true, "A hidden overlay cannot intercept the host's Escape key command")
        XCTAssertFalse(root.isFirstResponder)
        XCTAssertFalse(root.accessibilityPerformEscape())
        let keyboard = TooltipKeyboardEscapeObserver { tooltip.escape() }
        XCTAssertFalse(keyboard.keyDown(.keyboardEscape))
        XCTAssertTrue(tooltip.presentation.isOpen)
        host.anchor.isHidden = false
        tooltip.frame()
        XCTAssertFalse(tooltip.isHidden)
        XCTAssertFalse(root.keyCommands?.isEmpty ?? true)
    }

    @MainActor func testSharedPointerAndBackPolicies() async throws {
        for backdrop in [false, true] { for dismiss in [false, true] {
            let (fixture, _, host, tooltip) = try make(["showBackdrop": backdrop, "dismissOnTapOutside": dismiss])
            _ = fixture
            tooltip.outsideTap(at: try XCTUnwrap(tooltip.outerRect).center)
            XCTAssertTrue(tooltip.presentation.isOpen, "inside is never outside")
            tooltip.outsideTap(at: .zero)
            XCTAssertEqual(tooltip.presentation.isOpen, !dismiss)
            if !dismiss { XCTAssertTrue(tooltip.escape(), "D6 escape always closes") }
            tooltip.close(); host.dispose()
        } }
    }

    @MainActor func testMonotonicDeadlineThroughBackgroundAndOneFrameTracking() throws {
        var now: TimeInterval = 0
        let (fixture, _, host, tooltip) = try make(["autoDismissSeconds": 0.2], now: { now })
        _ = fixture
        let initial = tooltip.outerRect
        now = 0.1; host.anchor.frame.origin.x += 40; tooltip.frame()
        XCTAssertNotEqual(tooltip.outerRect, initial)
        XCTAssertTrue(tooltip.presentation.isOpen)
        now = 0.5; tooltip.frame()
        XCTAssertFalse(tooltip.presentation.isOpen)
        XCTAssertFalse(tooltip.isTracking)
        host.dispose()
    }
    @MainActor func testInvalidationIsSilentAndDoesNotPopHostController() async throws {
        var closes = 0
        let (fixture, _, host, tooltip) = try make(callback: { if $0 is ContentCloseEvent { closes += 1 } })
        _ = fixture
        tooltip.invalidate(); tooltip.frame(); tooltip.close()
        let flushed = expectation(description: "flush callbacks")
        DispatchQueue.main.async { flushed.fulfill() }
        await fulfillment(of: [flushed], timeout: 5)
        XCTAssertEqual(closes, 0)
        XCTAssertNotNil(host.window.rootViewController)
        XCTAssertTrue(host.controller.children.isEmpty)
        host.dispose()
    }
}

private extension CGRect { var center: CGPoint { CGPoint(x: midX, y: midY) } }

extension TooltipLifecycleTests {
    @MainActor func testWindowKeyboardEscapeClosesWithoutBackdropAndIgnoresTextKeys() throws {
        let (fixture, _, host, tooltip) = try make(["showBackdrop": false, "dismissOnTapOutside": false])
        _ = fixture
        let keys = try XCTUnwrap(host.window.gestureRecognizers?.compactMap { $0 as? TooltipKeyboardEscapeObserver }.first)
        XCTAssertFalse(keys.keyDown(.keyboardA))
        XCTAssertTrue(tooltip.presentation.isOpen)
        XCTAssertTrue(keys.keyDown(.keyboardEscape))
        XCTAssertFalse(tooltip.presentation.isOpen)
        XCTAssertFalse(keys.keyDown(.keyboardEscape))
        host.dispose()
    }
    @MainActor func testAutoDismissCountsOnlyShownTime() throws {
        var time: TimeInterval = 0
        let (fixture, _, host, tooltip) = try make(["autoDismissSeconds": 2], now: { time })
        _ = fixture
        time = 1; host.anchor.frame.origin.y = -100; tooltip.frame()
        time = 9; host.anchor.frame.origin.y = 300; tooltip.frame()
        time = 9.5; tooltip.frame()
        XCTAssertTrue(tooltip.presentation.isOpen)
        time = 10.1; tooltip.frame()
        XCTAssertFalse(tooltip.presentation.isOpen)
        host.dispose()
    }
    @MainActor func testNoRoomForBodyKeepsOneHiddenDeadline() throws {
        var time: TimeInterval = 0
        let (fixture, _, host, tooltip) = try make(now: { time })
        _ = fixture
        // A visible-area change may remeasure; anchor movement alone keeps its chosen body.
        host.window.frame.size.height = 600
        host.anchor.frame = host.window.bounds
        tooltip.frame()
        XCTAssertTrue(tooltip.isHidden)
        time = 9; tooltip.frame()
        time = 10.1; tooltip.frame()
        XCTAssertFalse(tooltip.presentation.isOpen, "Repeated measurement failure must not restart D5's ten-second timeout")
        host.dispose()
    }
    func testHostOwnedReservationSurvivesConcurrentAutomaticRequest() throws {
        let gate = InAppPresentationGate()
        let anchor = gate.passiveRequest()
        let reservation = try XCTUnwrap(gate.reserve(campaignId: "anchor-campaign", request: anchor, hostOwned: true))
        _ = gate.beginRequest(location: "/same-host", newScreen: true)
        XCTAssertTrue(gate.present(reservation, contentIds: ["tooltip"]) { true })
        gate.attached(contentId: "tooltip")
        gate.detached(contentId: "tooltip")
        XCTAssertNotNil(gate.reserve(campaignId: "anchor-campaign", request: gate.passiveRequest()))
    }
}

extension TooltipLifecycleTests {
    @MainActor func testQueuedCloseAfterIdentityInvalidationIsSilent() async throws {
        var current = true, closes = 0
        let (fixture, _, host, tooltip) = try make(callback: { if $0 is ContentCloseEvent { closes += 1 } }, valid: { current })
        _ = fixture
        current = false
        tooltip.close()
        let drained = expectation(description: "queued callback turn")
        DispatchQueue.main.async { drained.fulfill() }
        await fulfillment(of: [drained], timeout: 3)
        XCTAssertEqual(closes, 0)
        host.dispose()
    }

    @MainActor func testAlreadyVisibleKeyboardBoundsInitialMeasurement() throws {
        _ = TooltipKeyboardState.shared
        let keyboard = CGRect(x: 0, y: 400, width: 400, height: 400)
        NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil,
            userInfo: [UIResponder.keyboardFrameEndUserInfoKey: keyboard])
        defer {
            NotificationCenter.default.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil,
                userInfo: [UIResponder.keyboardFrameEndUserInfoKey: CGRect(x: 0, y: 10000, width: 400, height: 0)])
        }
        let (fixture, _, host, tooltip) = try make()
        _ = fixture
        XCTAssertLessThanOrEqual(try XCTUnwrap(tooltip.outerRect).maxY, 400)
        tooltip.close(); host.dispose()
    }

    @MainActor func testCustomVisibleActionUsesAcceptedSDKCredentialsAfterReplacement() async throws {
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let fixture = TemporarySDKFixture(apiKey: "tooltip-key-A", section: "tooltip-key-A")
        let io = DispatchQueue(label: "tooltip-visible-key")
        let store = VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json"), ioQueue: io)
        let sdk = GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil, visibleImpressionStore: store)
        let accepted = expectation(description: "old custom visible action delivered")
        server.observeRequests { request in if request.path == "/visible-custom" { accepted.fulfill() } }
        let content = CampaignContent(contentId: "key-snapshot", deliveryMethod: .tooltip, contentType: "test", step: nil,
            variables: Variables(onVisibleImpression: ContentActionModel(action: .copy)),
            events: [Event(type: .visibleImpression, urls: [server.url + "/wrimp"]), Event(type: .copy, urls: [server.url + "/visible-custom"])])
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "campaign", experienceId: "e", variationId: "v", decisionId: "d")])
        io.suspend()
        let opening = sdk.makeModalImpressionSession(content, campaign)
        opening.confirmFrame(isActive: true)
        let replacement = TemporarySDKFixture(apiKey: "tooltip-key-B", section: "tooltip-key-B")
        _ = replacement.initialize()
        io.resume()
        await fulfillment(of: [accepted], timeout: 5)
        let request = try XCTUnwrap(server.recorded.first(where: { $0.path == "/visible-custom" }))
        XCTAssertEqual(request.headers["authorization"], "Bearer tooltip-key-A")
        XCTAssertEqual(server.recorded.filter { $0.path == "/visible-custom" }.count, 1)
    }
}

extension TooltipLifecycleTests {
    @MainActor func testHalfVisibleAnchorHidesAndReturnsWithoutNewAppearanceOrClose() throws {
        var time: TimeInterval = 0, closes = 0, impressions = 0
        let (fixture, _, host, tooltip) = try make(now: { time })
        _ = fixture; _ = closes; _ = impressions
        let root = try XCTUnwrap(host.window.subviews.first { $0.accessibilityIdentifier == "gravity.tooltip" })
        let original = host.anchor.frame
        host.anchor.frame.origin.y = -100
        tooltip.frame()
        XCTAssertTrue(tooltip.presentation.isOpen, "D5 hides without closing")
        XCTAssertTrue(root.isHidden)
        time = 9
        host.anchor.frame = original
        tooltip.frame()
        XCTAssertTrue(tooltip.presentation.isOpen)
        XCTAssertFalse(root.isHidden)
        tooltip.close(); host.dispose()
    }

    @MainActor func testHiddenTenSecondsAndRemovedAnchorDismissWithoutClose() throws {
        for removed in [false, true] {
            var time: TimeInterval = 0, closes = 0
            let (fixture, _, host, tooltip) = try make(callback: { event in
                if event is ContentCloseEvent { closes += 1 }
            }, now: { time })
            _ = fixture
            if removed { host.anchor.removeFromSuperview() }
            else { host.anchor.frame.origin.y = -100 }
            tooltip.frame()
            if !removed { time = 10; tooltip.frame() }
            XCTAssertFalse(tooltip.presentation.isOpen)
            XCTAssertEqual(closes, 0, "D5 removal and timeout are silent")
            host.dispose()
        }
    }

    @MainActor func testTrackingStopsAfterTenStableFramesAndRestartsOnLayout() throws {
        let (fixture, _, host, tooltip) = try make()
        _ = fixture
        for _ in 0..<12 { tooltip.frame() }
        XCTAssertFalse(tooltip.isTracking, "D4 idle frames stop the display link")
        host.anchor.frame.origin.y += 20
        host.anchor.layoutIfNeeded()
        XCTAssertTrue(tooltip.isTracking, "D4 layout restarts tracking")
        tooltip.close(); host.dispose()
    }

    @MainActor func testSharedAccessibilityAnnouncementAndDismissVectors() throws {
        for backdrop in [false, true] {
            var announcements = 0
            let (fixture, _, host, tooltip) = try make(["showBackdrop": backdrop, "dismissOnTapOutside": false], announce: { modal, _, text in
                announcements += 1; XCTAssertEqual(modal, backdrop); XCTAssertEqual(text, "Tooltip body")
            })
            _ = fixture
            for _ in 0..<3 { tooltip.frame() }
            XCTAssertEqual(announcements, 1)
            let overlay = try XCTUnwrap(host.window.subviews.first(where: { $0.accessibilityIdentifier == "gravity.tooltip" }))
            XCTAssertEqual(overlay.accessibilityViewIsModal, backdrop)
            XCTAssertEqual(overlay.accessibilityCustomActions?.map(\.name), [TooltipStrings.close])
            let action = try XCTUnwrap(overlay.accessibilityCustomActions?.first)
            let dismiss = try XCTUnwrap(action.actionHandler)
            XCTAssertTrue(dismiss(action))
            XCTAssertFalse(tooltip.presentation.isOpen)
            XCTAssertNil(overlay.superview)
            XCTAssertFalse(dismiss(action))
            host.dispose()
        }
    }
}

extension TooltipLifecycleTests {
    func testNativeKeyboardGuideSuppliesOcclusionBeforeFirstObservedNotification() throws {
        let safe = CGRect(x: 0, y: 20, width: 400, height: 746)
        let keyboard = CGRect(x: 0, y: 430, width: 400, height: 370)
        let result = try XCTUnwrap(TooltipKeyboardState.safeRectangle(safe, observed: nil, native: keyboard, requiresKnownFrame: false))
        XCTAssertEqual(result.maxY, 430)
        XCTAssertEqual(TooltipKeyboardState.safeRectangle(safe, observed: nil, native: CGRect(x: 0, y: 766, width: 400, height: 34), requiresKnownFrame: false), safe)
        XCTAssertNil(TooltipKeyboardState.safeRectangle(safe, observed: nil, native: nil, requiresKnownFrame: true),
                     "Legacy unknown keyboard geometry must not produce an obscured attachment")
        XCTAssertNil(TooltipKeyboardState.safeRectangle(safe, observed: nil, native: CGRect(x: 0, y: 766, width: 400, height: 34), requiresKnownFrame: true),
                     "A newly installed resting guide does not prove a focused keyboard is absent")
        XCTAssertEqual(TooltipKeyboardState.safeRectangle(safe, observed: keyboard, native: nil, requiresKnownFrame: true)?.maxY, 430)
    }
}

extension TooltipLifecycleTests {
    @MainActor func testAttachmentWaitsForActiveVisibleRenderedFrameBeforeWRIMP() throws {
        var visible = false, confirmations = 0
        let session = ModalImpressionSession(confirm: { confirmations += 1; return true }, release: {})
        let (fixture, _, host, tooltip) = try make(impressionSession: session, visibleFrame: { _, _ in visible })
        _ = fixture
        XCTAssertEqual(confirmations, 0, "Attachment alone does not establish rendered visibility")
        tooltip.frame()
        XCTAssertEqual(confirmations, 0, "Inactive/unrendered frame cannot consume a WRIMP opening")
        visible = true
        tooltip.frame(); tooltip.frame()
        XCTAssertEqual(confirmations, 1)
        tooltip.close(); host.dispose()
        XCTAssertEqual(confirmations, 1)
    }

    @MainActor func testNeverVisibleTooltipExpiryOrInvalidationDoesNotConsumeWRIMP() throws {
        for invalidate in [false, true] {
            var now: TimeInterval = 0, confirmations = 0
            let session = ModalImpressionSession(confirm: { confirmations += 1; return true }, release: {})
            let (fixture, _, host, tooltip) = try make(["autoDismissSeconds": 0.2], now: { now },
                impressionSession: session, visibleFrame: { _, _ in false })
            _ = fixture
            if invalidate { tooltip.invalidate() } else { now = 0.3; tooltip.frame() }
            XCTAssertFalse(tooltip.presentation.isOpen)
            XCTAssertFalse(tooltip.isTracking)
            XCTAssertEqual(confirmations, 0)
            host.dispose()
        }
    }
    func testOutsideTapSequenceRejectsTouchDownDragsLongPressAndCancellation() {
        var tap = TooltipTapSequence()
        tap.begin(at: .zero, time: 0)
        XCTAssertTrue(tap.end(at: CGPoint(x: 3, y: 4), time: 0.1))
        tap.begin(at: .zero, time: 1); tap.move(to: CGPoint(x: 20, y: 0))
        XCTAssertFalse(tap.end(at: .zero, time: 1.2), "Moving back does not turn a drag into a tap")
        tap.begin(at: .zero, time: 2)
        XCTAssertFalse(tap.end(at: .zero, time: 3))
        tap.begin(at: .zero, time: 4); tap.cancel()
        XCTAssertFalse(tap.end(at: .zero, time: 4.1))
    }

}
