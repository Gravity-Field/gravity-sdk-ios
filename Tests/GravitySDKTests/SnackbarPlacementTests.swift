import XCTest
import SwiftUI
import UIKit
@testable import GravitySDK

final class SnackbarPlacementTests: XCTestCase {
    @MainActor func testLandscapeMarginsAreSixteenPointsInsideSafeArea() async throws {
        let parent = UIViewController()
        parent.additionalSafeAreaInsets = UIEdgeInsets(top: 0, left: 62, bottom: 0, right: 62)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 874, height: 402))
        window.rootViewController = parent
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let (fixture, sdk, content, campaign) = fixture()
        defer { sdk.dismissInApp(contentId: content.contentId) }
        XCTAssertTrue(sdk.showBackendContent(parent, content, campaign))
        let hosting = try XCTUnwrap(host(in: parent))
        await layout(hosting, in: parent)

        XCTAssertEqual(parent.view.safeAreaInsets.left, 62, accuracy: 0.5)
        XCTAssertEqual(hosting.view.frame.minX, 78, accuracy: 0.5)
        XCTAssertEqual(hosting.view.frame.maxX, parent.view.bounds.maxX - parent.view.safeAreaInsets.right - 16, accuracy: 0.5)
        let probe = try XCTUnwrap(descendants(in: hosting.view).compactMap { $0 as? ModalFrameProbe.FrameView }.first)
        let rendered = probe.convert(probe.bounds, to: parent.view)
        XCTAssertEqual(rendered.minX, 78, accuracy: 0.5, "SwiftUI must not apply horizontal safe-area padding a second time")
        XCTAssertEqual(rendered.maxX, hosting.view.frame.maxX, accuracy: 0.5)
        withExtendedLifetime(fixture) {}
    }

    @MainActor func testNavigationHostWithoutAutomaticSizingHasHeightAndReceivesTouches() async throws {
        let appeared = expectation(description: "legacy-sized snackbar paints")
        let (fixture, sdk, content, campaign) = fixture(callback: { event in
            if event is ContentImpressionEvent { appeared.fulfill() }
        })
        let navigation = UINavigationController(rootViewController: UIViewController())
        let window = show(navigation)
        defer { sdk.dismissInApp(contentId: content.contentId); window.isHidden = true; window.rootViewController = nil }
        XCTAssertTrue(sdk.showBackendContent(navigation, content, campaign))
        let hosting = try XCTUnwrap(host(in: navigation))
        if #available(iOS 16.0, *) { hosting.sizingOptions = [] }
        await fulfillment(of: [appeared], timeout: 3)
        navigation.view.layoutIfNeeded()
        XCTAssertGreaterThan(hosting.view.bounds.height, 0)
        let probe = try XCTUnwrap(descendants(in: hosting.view).compactMap { $0 as? ModalFrameProbe.FrameView }.first)
        let settled = expectation(description: "entry transition reaches the hosting frame")
        let signal = PlacementFrameSignal {
            let frame = probe.convert(probe.bounds, to: hosting.view)
            return abs(frame.minY) < 0.5 && frame.height > 0
        } onFrame: { settled.fulfill() }
        signal.start()
        defer { signal.stop() }
        await fulfillment(of: [settled], timeout: 3)
        let visibleFrame = probe.convert(probe.bounds, to: window)
        let hit = window.hitTest(CGPoint(x: visibleFrame.midX, y: visibleFrame.midY), with: nil)
        XCTAssertTrue(hit === hosting.view || hit?.isDescendant(of: hosting.view) == true,
            "UIKit touch routing must reach the snackbar's hosting view")
        withExtendedLifetime(fixture) {}
    }

    @MainActor func testAccessibilityEscapeDismissesSnackbarOnce() async throws {
        try await requireAccessibilityElements()
        let appeared = expectation(description: "snackbar accessible after first frame")
        let closed = expectation(description: "escape closes snackbar")
        var closes = 0
        let (fixture, sdk, content, campaign) = fixture(callback: { event in
            if event is ContentImpressionEvent { appeared.fulfill() }
            if event is ContentCloseEvent { closes += 1; closed.fulfill() }
        })
        let parent = UIViewController()
        let window = show(parent)
        defer { sdk.dismissInApp(contentId: content.contentId); window.isHidden = true; window.rootViewController = nil }
        XCTAssertTrue(sdk.showBackendContent(parent, content, campaign))
        let hosting = try XCTUnwrap(host(in: parent))
        await fulfillment(of: [appeared], timeout: 3)
        let handled = accessibleObjects(hosting.view).contains { $0.accessibilityPerformEscape() }
        XCTAssertTrue(handled, "An accessible element must provide the escape action")
        if handled { await fulfillment(of: [closed], timeout: 2) }
        XCTAssertEqual(closes, 1)
        XCTAssertTrue(parent.children.isEmpty)
        withExtendedLifetime(fixture) {}
    }

    @MainActor func testSnackbarIsPlacedBelowSafeAreaTop() async throws {
        for template in [TemplateSystemName.snackbar1, .snackbar2] {
            let parent = UIViewController()
            let window = show(parent)
            defer { window.isHidden = true; window.rootViewController = nil }
            let (fixture, sdk, content, campaign) = fixture(template: template)
            defer { sdk.dismissInApp(contentId: content.contentId) }
            XCTAssertTrue(sdk.showBackendContent(parent, content, campaign))
            let hosting = try XCTUnwrap(host(in: parent))
            await layout(hosting, in: parent)

            XCTAssertEqual(hosting.view.frame.minY, parent.view.safeAreaInsets.top + 8, accuracy: 0.5)
            XCTAssertEqual(hosting.view.frame.minX, 16, accuracy: 0.5)
            XCTAssertEqual(hosting.view.frame.maxX, parent.view.bounds.maxX - 16, accuracy: 0.5)
            withExtendedLifetime(fixture) {}
        }
    }

    @MainActor func testSnackbarIsPlacedBelowNavigationBar() async throws {
        let root = UIViewController()
        root.title = "Navigation"
        let navigation = UINavigationController(rootViewController: root)
        let window = show(navigation)
        defer { window.isHidden = true; window.rootViewController = nil }
        let (fixture, sdk, content, campaign) = fixture()
        defer { sdk.dismissInApp(contentId: content.contentId) }
        XCTAssertTrue(sdk.showBackendContent(navigation, content, campaign))
        let hosting = try XCTUnwrap(host(in: navigation))
        await layout(hosting, in: navigation)

        XCTAssertEqual(hosting.view.frame.minY, navigation.navigationBar.frame.maxY + 8, accuracy: 0.5)
        XCTAssertGreaterThan(hosting.view.bounds.height, 0, "The snackbar must have a hit area for swipe dismissal")
        let barContainer = try XCTUnwrap(navigation.view.subviews.first { $0 === navigation.navigationBar
            || navigation.navigationBar.isDescendant(of: $0) })
        let barIndex = try XCTUnwrap(navigation.view.subviews.firstIndex(of: barContainer))
        let snackbarIndex = try XCTUnwrap(navigation.view.subviews.firstIndex(of: hosting.view))
        XCTAssertGreaterThan(snackbarIndex, barIndex, "The overlay stays above the navigation bar's view")
        withExtendedLifetime(fixture) {}
    }

    @MainActor func testSnackbarIsPlacedBelowNestedNavigationBarInTargetCoordinates() async throws {
        let parent = UIViewController()
        let navigation = UINavigationController(rootViewController: UIViewController())
        parent.addChild(navigation)
        parent.view.addSubview(navigation.view)
        navigation.view.frame = CGRect(x: 0, y: 30, width: 320, height: 600)
        navigation.didMove(toParent: parent)
        let window = show(parent)
        defer { window.isHidden = true; window.rootViewController = nil }
        let (fixture, sdk, content, campaign) = fixture()
        defer { sdk.dismissInApp(contentId: content.contentId) }
        XCTAssertTrue(sdk.showBackendContent(parent, content, campaign))
        let hosting = try XCTUnwrap(host(in: parent))
        await layout(hosting, in: parent)

        let barBottom = navigation.navigationBar.convert(navigation.navigationBar.bounds, to: parent.view).maxY
        XCTAssertEqual(hosting.view.frame.minY, barBottom + 8, accuracy: 0.5)
        withExtendedLifetime(fixture) {}
    }

    @MainActor func testSwitchingTabsKeepsSnackbarBelowSafeAreaWhenNavigationBarLeavesWindow() async throws {
        let navigation = UINavigationController(rootViewController: UIViewController())
        let tabs = UITabBarController()
        tabs.viewControllers = [navigation, UIViewController()]
        let window = show(tabs)
        defer { window.isHidden = true; window.rootViewController = nil }
        let (fixture, sdk, content, campaign) = fixture()
        defer { sdk.dismissInApp(contentId: content.contentId) }
        XCTAssertNotNil(navigation.navigationBar.window)
        XCTAssertTrue(sdk.showBackendContent(tabs, content, campaign))
        let hosting = try XCTUnwrap(host(in: tabs))
        await layout(hosting, in: tabs)

        let barBottom = navigation.navigationBar.convert(navigation.navigationBar.bounds, to: tabs.view).maxY
        XCTAssertEqual(hosting.view.frame.minY, barBottom + 8, accuracy: 0.5)
        XCTAssertFalse(hosting.view.hasAmbiguousLayout)
        print("Tab switch before: hosting=\(hosting.view.frame), ambiguous=\(hosting.view.hasAmbiguousLayout)")

        tabs.selectedIndex = 1
        // Some iOS versions keep the hidden tab in the window; the anchor must be gone here.
        if navigation.navigationBar.window != nil { navigation.view.removeFromSuperview() }
        tabs.view.setNeedsLayout()
        window.layoutIfNeeded()
        await layout(hosting, in: tabs)

        XCTAssertNil(navigation.navigationBar.window, "Reproduce removal of the required navigation-bar anchor")
        print("Tab switch after: hosting=\(hosting.view.frame), ambiguous=\(hosting.view.hasAmbiguousLayout), safeTop=\(tabs.view.safeAreaInsets.top)")
        XCTAssertEqual(hosting.view.frame.minY, tabs.view.safeAreaInsets.top + 8, accuracy: 0.5)
        XCTAssertFalse(hosting.view.hasAmbiguousLayout, "A persistent safe-area fallback must determine the vertical position")
        withExtendedLifetime(fixture) {}
    }

    @MainActor func testHiddenNavigationBarUsesSafeAreaTop() async throws {
        let navigation = UINavigationController(rootViewController: UIViewController())
        navigation.setNavigationBarHidden(true, animated: false)
        let window = show(navigation)
        defer { window.isHidden = true; window.rootViewController = nil }
        let (fixture, sdk, content, campaign) = fixture()
        defer { sdk.dismissInApp(contentId: content.contentId) }
        XCTAssertTrue(sdk.showBackendContent(navigation, content, campaign))
        let hosting = try XCTUnwrap(host(in: navigation))
        await layout(hosting, in: navigation)

        XCTAssertEqual(hosting.view.frame.minY, navigation.view.safeAreaInsets.top + 8, accuracy: 0.5)
        withExtendedLifetime(fixture) {}
    }

    @MainActor func testDismissDuringEnterAnimationClosesOnce() async throws {
        let parent = UIViewController()
        let window = show(parent)
        defer { window.isHidden = true; window.rootViewController = nil }
        let appeared = expectation(description: "first positive frame during entry")
        let closed = expectation(description: "one close")
        closed.assertForOverFulfill = true
        var sdk: GravitySDK!
        var closes = 0
        var dismissResults: [Bool] = []
        var elapsed: TimeInterval?
        let started = ProcessInfo.processInfo.systemUptime
        let (fixture, createdSDK, content, campaign) = fixture(callback: { event in
            if event is ContentImpressionEvent {
                elapsed = ProcessInfo.processInfo.systemUptime - started
                appeared.fulfill()
                sdk.dismissInApp(contentId: "placement") { dismissResults.append($0) }
                sdk.dismissInApp(contentId: "placement") { dismissResults.append($0) }
            }
            if event is ContentCloseEvent { closes += 1; closed.fulfill() }
        })
        sdk = createdSDK
        XCTAssertTrue(sdk.showBackendContent(parent, content, campaign))
        await fulfillment(of: [appeared, closed], timeout: 5)

        XCTAssertLessThan(try XCTUnwrap(elapsed), 0.3, "Dismiss while the entry transition is still running")
        XCTAssertTrue(parent.children.isEmpty)
        XCTAssertEqual(dismissResults, [true, false])
        XCTAssertEqual(closes, 1)
        // Let the original timer finish too: it must not produce a second close.
        let timerFinished = expectation(description: "original auto-dismiss deadline passed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.4) { timerFinished.fulfill() }
        await fulfillment(of: [timerFinished], timeout: 6)
        XCTAssertEqual(closes, 1)
        XCTAssertTrue(parent.children.isEmpty)
        withExtendedLifetime(fixture) {}
    }

    @MainActor func testHostingViewExposesAccessibilityElements() async throws {
        try await requireAccessibilityElements()
        let parent = UIViewController()
        let window = show(parent)
        defer { window.isHidden = true; window.rootViewController = nil }
        let (fixture, sdk, content, campaign) = fixture()
        defer { sdk.dismissInApp(contentId: content.contentId) }
        XCTAssertTrue(sdk.showBackendContent(parent, content, campaign))
        let hosting = try XCTUnwrap(host(in: parent))
        await layout(hosting, in: parent)

        XCTAssertFalse((hosting.view.accessibilityElements ?? []).isEmpty,
            "SwiftUI text must remain exposed to VoiceOver after adding the drag gesture")
        withExtendedLifetime(fixture) {}
    }

    @MainActor private func fixture(template: TemplateSystemName = .snackbar1,
        callback: GravityEventCallback? = nil) -> (TemporarySDKFixture, GravitySDK, CampaignContent, Campaign) {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize(callback: callback)
        let content = CampaignContent(contentId: "placement", templateSystemName: template,
            deliveryMethod: .snackBar, contentType: "test", step: 0,
            variables: Variables(frameUI: FrameUI(container: Container()),
                elements: [Element(type: .text, text: "Accessible snackbar")]), events: [])
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "placement-campaign",
            experienceId: "e", variationId: "v", decisionId: "d")])
        return (fixture, sdk, content, campaign)
    }

    /// Some iOS versions build SwiftUI accessibility elements only for an assistive technology.
    @MainActor private func requireAccessibilityElements() async throws {
        let plain = UIHostingController(rootView: Text("plain"))
        let window = show(plain)
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<50 where (plain.view.accessibilityElements ?? []).isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }
        try XCTSkipIf((plain.view.accessibilityElements ?? []).isEmpty, "No SwiftUI accessibility elements even without the SDK")
    }

    @MainActor private func show(_ parent: UIViewController) -> UIWindow {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = parent
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        parent.view.layoutIfNeeded()
        return window
    }

    @MainActor private func host(in controller: UIViewController) -> UIHostingController<GravitySnackbarContent>? {
        for view in controller.view.subviews {
            var responder: UIResponder? = view
            while let current = responder {
                if let hosting = current as? UIHostingController<GravitySnackbarContent> { return hosting }
                if current === controller { break }
                responder = current.next
            }
        }
        return nil
    }

    @MainActor private func descendants(in view: UIView) -> [UIView] {
        view.subviews + view.subviews.flatMap { descendants(in: $0) }
    }

    @MainActor private func accessibleObjects(_ object: NSObject, depth: Int = 0) -> [NSObject] {
        guard depth < 6 else { return [] }
        let children = object.accessibilityElements?.compactMap { $0 as? NSObject } ?? []
        return [object] + children.flatMap { accessibleObjects($0, depth: depth + 1) }
    }

    @MainActor private func layout(_ hosting: UIHostingController<GravitySnackbarContent>, in parent: UIViewController) async {
        let rendered = expectation(description: "snackbar has a committed frame")
        let signal = PlacementFrameSignal {
            parent.view.layoutIfNeeded()
            hosting.view.layoutIfNeeded()
            return hosting.view.layer.presentation() != nil && hosting.view.bounds.height > 0
        } onFrame: { rendered.fulfill() }
        signal.start()
        defer { signal.stop() }
        await fulfillment(of: [rendered], timeout: 5)
    }
}

@MainActor private final class PlacementFrameSignal: NSObject {
    private let condition: () -> Bool
    private let onFrame: () -> Void
    private var link: CADisplayLink?

    init(condition: @escaping () -> Bool, onFrame: @escaping () -> Void) {
        self.condition = condition
        self.onFrame = onFrame
    }
    func start() {
        link = CADisplayLink(target: self, selector: #selector(sample))
        link?.add(to: .main, forMode: .common)
    }
    func stop() { link?.invalidate(); link = nil }
    @objc private func sample() {
        guard condition() else { return }
        stop()
        onFrame()
    }
}
