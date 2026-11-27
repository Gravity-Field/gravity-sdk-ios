import XCTest
import SwiftUI
import UIKit
@testable import GravitySDK

final class SnackbarContainerTests: XCTestCase {
    @MainActor func testRootSwapReleasesNavigationHostClosesPresentationAndAdmitsNextSnackbar() async throws {
        let appeared = expectation(description: "first snackbar has appeared before root swap")
        var closes = 0
        let (fixture, sdk, content, campaign) = fixture(callback: { event in
            if let impression = event as? ContentImpressionEvent,
               impression.content.contentId == "container-snackbar" { appeared.fulfill() }
            if let close = event as? ContentCloseEvent,
               close.content.contentId == "container-snackbar" { closes += 1 }
        })
        let newRoot = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        weak var weakTarget: UIViewController?
        weak var weakHost: UIViewController?
        defer {
            sdk.dismissInApp(contentId: content.contentId)
            sdk.dismissInApp(contentId: "after-root-swap")
            window.isHidden = true
            window.rootViewController = nil
        }
        do {
            let target = UINavigationController(rootViewController: UIViewController())
            weakTarget = target
            window.rootViewController = target
            window.makeKeyAndVisible()
            XCTAssertTrue(sdk.showBackendContent(target, content, campaign))
            weakHost = try XCTUnwrap(host(in: target))
            await fulfillment(of: [appeared], timeout: 3)
            window.rootViewController = newRoot
        }
        await waitForUI("root swap releases target and host without waiting for the timer", timeout: 1) {
            weakTarget == nil && weakHost == nil
        }
        XCTAssertNil(weakTarget)
        XCTAssertNil(weakHost)
        XCTAssertEqual(closes, 1, "External container removal follows the existing presentation close lifecycle")
        let next = CampaignContent(contentId: "after-root-swap", templateSystemName: .snackbar1,
            deliveryMethod: .snackBar, contentType: "test", step: 0, variables: content.variables, events: [])
        XCTAssertTrue(sdk.showBackendContent(newRoot, next, campaign),
            "This also exercises new-opening admission when merged with the duration branch")
        let dismissed = expectation(description: "old presentation has already been unregistered")
        sdk.dismissInApp(contentId: content.contentId) { result in
            XCTAssertFalse(result)
            dismissed.fulfill()
        }
        await fulfillment(of: [dismissed], timeout: 1)
        XCTAssertEqual(closes, 1)
        withExtendedLifetime(fixture) {}
    }

    @MainActor func testRootSwapBeforeFirstFrameReleasesContainerWithoutTracking() async throws {
        var impressions = 0
        var closes = 0
        let (fixture, sdk, content, campaign) = fixture(callback: { event in
            if event is ContentImpressionEvent { impressions += 1 }
            if event is ContentCloseEvent { closes += 1 }
        })
        let window = UIWindow(frame: UIScreen.main.bounds)
        weak var weakHost: UIViewController?
        defer { sdk.dismissInApp(contentId: content.contentId); window.isHidden = true; window.rootViewController = nil }
        do {
            let target = UINavigationController(rootViewController: UIViewController())
            window.rootViewController = target
            window.makeKeyAndVisible()
            XCTAssertTrue(sdk.showBackendContent(target, content, campaign))
            weakHost = try XCTUnwrap(host(in: target))
            window.rootViewController = UIViewController()
        }
        await waitForUI("unpainted container host released", timeout: 1) { weakHost == nil }
        XCTAssertNil(weakHost)
        XCTAssertEqual(impressions, 0)
        XCTAssertEqual(closes, 0)
        withExtendedLifetime(fixture) {}
    }

    @MainActor func testNavigationStackStaysUnchangedAndBackReturnsToRoot() throws {
        let root = UIViewController()
        let navigation = UINavigationController(rootViewController: root)
        let window = show(navigation)
        let (fixture, sdk, content, campaign) = fixture()
        defer { sdk.dismissInApp(contentId: content.contentId); window.isHidden = true; window.rootViewController = nil }

        XCTAssertTrue(sdk.showBackendContent(navigation, content, campaign))
        XCTAssertEqual(navigation.viewControllers.count, 1)
        XCTAssertTrue(navigation.topViewController === root)
        let hosting = try XCTUnwrap(host(in: navigation))
        XCTAssertNil(hosting.parent)
        XCTAssertTrue(hosting.view.superview === navigation.view)

        let pushed = UIViewController()
        navigation.pushViewController(pushed, animated: false)
        XCTAssertEqual(navigation.viewControllers.count, 2)
        XCTAssertTrue(navigation.popViewController(animated: false) === pushed)
        XCTAssertTrue(navigation.topViewController === root)
        XCTAssertEqual(navigation.viewControllers.count, 1)
        withExtendedLifetime(fixture) {}
    }

    @MainActor func testTabControllerKeepsItsManagedControllers() throws {
        let tabs = UITabBarController()
        let first = UIViewController()
        let second = UIViewController()
        tabs.viewControllers = [first, second]
        let window = show(tabs)
        let (fixture, sdk, content, campaign) = fixture()
        defer { sdk.dismissInApp(contentId: content.contentId); window.isHidden = true; window.rootViewController = nil }

        XCTAssertTrue(sdk.showBackendContent(tabs, content, campaign))
        XCTAssertEqual(tabs.viewControllers?.count, 2)
        XCTAssertEqual(tabs.children.count, 2)
        XCTAssertTrue(tabs.selectedViewController === first)
        XCTAssertNil(try XCTUnwrap(host(in: tabs)).parent)
        withExtendedLifetime(fixture) {}
    }

    @MainActor func testSplitAndPageControllersKeepTheirManagedChildren() throws {
        let split = UISplitViewController()
        split.viewControllers = [UIViewController(), UIViewController()]
        let page = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        page.setViewControllers([UIViewController()], direction: .forward, animated: false)
        for container in [split, page] as [UIViewController] {
            let window = show(container)
            let original = container.children
            let (fixture, sdk, content, campaign) = fixture()
            defer { sdk.dismissInApp(contentId: content.contentId); window.isHidden = true; window.rootViewController = nil }

            XCTAssertTrue(sdk.showBackendContent(container, content, campaign))
            XCTAssertEqual(container.children, original, "\(type(of: container)) must retain only its managed children")
            XCTAssertNil(try XCTUnwrap(host(in: container)).parent)
            withExtendedLifetime(fixture) {}
        }
    }

    @MainActor func testPlainControllerKeepsTheHostingChild() throws {
        let parent = UIViewController()
        let window = show(parent)
        let (fixture, sdk, content, campaign) = fixture()
        defer { sdk.dismissInApp(contentId: content.contentId); window.isHidden = true; window.rootViewController = nil }

        XCTAssertTrue(sdk.showBackendContent(parent, content, campaign))
        let hosting = try XCTUnwrap(host(in: parent))
        XCTAssertTrue(hosting.parent === parent)
        XCTAssertTrue(parent.children.contains { $0 === hosting })
        withExtendedLifetime(fixture) {}
    }

    @MainActor func testContainerHostSurvivesWhileVisibleTracksOnceAndIsReleasedOnClose() async throws {
        let appeared = expectation(description: "snackbar has a visible content frame")
        let visible = expectation(description: "snackbar has been at least half visible for one second")
        var impressions = 0
        var visibleImpressions = 0
        var closes = 0
        let (fixture, sdk, content, campaign) = fixture(callback: { event in
            if event is ContentImpressionEvent { impressions += 1; appeared.fulfill() }
            if event is ContentVisibleImpressionEvent { visibleImpressions += 1; visible.fulfill() }
            if event is ContentCloseEvent { closes += 1 }
        })
        let navigation = UINavigationController(rootViewController: UIViewController())
        let window = show(navigation)
        defer { sdk.dismissInApp(contentId: content.contentId); window.isHidden = true; window.rootViewController = nil }
        XCTAssertTrue(sdk.showBackendContent(navigation, content, campaign))
        weak var weakHost = host(in: navigation)
        XCTAssertNotNil(weakHost)
        XCTAssertNil(weakHost?.parent)
        await fulfillment(of: [appeared, visible], timeout: 3)
        XCTAssertNotNil(weakHost, "The presentation must keep a host alive without UIKit containment")
        let probe = try XCTUnwrap(probes(in: navigation.view).first)
        XCTAssertTrue(probe.window === window)
        let frame = probe.convert(probe.bounds, to: window)
        XCTAssertGreaterThan(frame.width, 0)
        XCTAssertGreaterThan(frame.height, 0)
        XCTAssertTrue(window.bounds.intersects(frame))
        XCTAssertEqual(impressions, 1)
        XCTAssertEqual(visibleImpressions, 1)

        var results: [Bool] = []
        let dismissed = expectation(description: "both dismissal callbacks")
        dismissed.expectedFulfillmentCount = 2
        sdk.dismissInApp(contentId: content.contentId) { results.append($0); dismissed.fulfill() }
        sdk.dismissInApp(contentId: content.contentId) { results.append($0); dismissed.fulfill() }
        await fulfillment(of: [dismissed], timeout: 2)
        XCTAssertEqual(results, [true, false])
        XCTAssertEqual(closes, 1)
        XCTAssertTrue(probes(in: navigation.view).isEmpty)
        await waitForUI("host released after close") { weakHost == nil }
        XCTAssertNil(weakHost)
        XCTAssertEqual(impressions, 1)
        XCTAssertEqual(visibleImpressions, 1)
        XCTAssertEqual(closes, 1)
        withExtendedLifetime(fixture) {}
    }

    @MainActor private func fixture(callback: GravityEventCallback? = nil) -> (TemporarySDKFixture, GravitySDK, CampaignContent, Campaign) {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize(callback: callback)
        let content = CampaignContent(contentId: "container-snackbar", templateSystemName: .snackbar1,
            deliveryMethod: .snackBar, contentType: "test", step: 0,
            variables: Variables(frameUI: FrameUI(container: Container()),
                elements: [Element(type: .text, text: "Container snackbar")]), events: [])
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "container-campaign",
            experienceId: "e", variationId: "v", decisionId: "d")])
        return (fixture, sdk, content, campaign)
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
                if let host = current as? UIHostingController<GravitySnackbarContent> { return host }
                if current === controller { break }
                responder = current.next
            }
        }
        return nil
    }

    @MainActor private func probes(in view: UIView) -> [ModalFrameProbe.FrameView] {
        (view as? ModalFrameProbe.FrameView).map { [$0] } ?? view.subviews.flatMap { probes(in: $0) }
    }

    @MainActor private func waitForUI(_ description: String, timeout: TimeInterval = 2,
        _ condition: @escaping () -> Bool) async {
        let ready = expectation(description: description)
        let signal = ContainerFrameSignal(condition: condition, onFrame: { ready.fulfill() })
        signal.start()
        defer { signal.stop() }
        await fulfillment(of: [ready], timeout: timeout)
    }
}

@MainActor private final class ContainerFrameSignal: NSObject {
    let condition: () -> Bool
    let onFrame: () -> Void
    var link: CADisplayLink?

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
