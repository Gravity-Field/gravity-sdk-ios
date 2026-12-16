import XCTest
import SwiftUI
import UIKit
@testable import GravitySDK

final class AnchorRegistrationTests: XCTestCase {
    @MainActor private func host() -> (UIWindow, UIViewController) {
        let controller = UIViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        return (window, controller)
    }
    @MainActor private func insert(_ selector: String, in host: UIViewController) -> GravityAnchorView {
        let view = GravityAnchorView(selector: selector)
        view.frame = CGRect(x: 25, y: 50, width: 100, height: 44)
        host.view.addSubview(view)
        return view
    }
    @MainActor private func nextUIRun() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor func testFirstHalfVisibleDuplicateWinsAndDisposalRevealsNext() throws {
        let (window, host) = host()
        defer { window.isHidden = true; window.rootViewController = nil }
        let selector = UUID().uuidString
        let first = insert(selector, in: host)
        let firstRegistration = try XCTUnwrap(first.anchorRegistration)
        let second = insert(selector, in: host)
        let secondRegistration = try XCTUnwrap(second.anchorRegistration)
        XCTAssertTrue(GravityAnchorRegistry.owns(firstRegistration))
        XCTAssertTrue(GravityAnchorRegistry.owns(secondRegistration))
        XCTAssertTrue(GravityAnchorRegistry.registration(selector: selector) === firstRegistration)
        first.isHidden = true
        XCTAssertTrue(GravityAnchorRegistry.registration(selector: selector) === secondRegistration)
        first.disposeRegistration()
        XCTAssertTrue(GravityAnchorRegistry.registration(selector: selector) === secondRegistration)
        second.disposeRegistration()
        XCTAssertNil(GravityAnchorRegistry.registration(selector: selector))
        let older = insert(selector, in: host)
        let newer = insert(selector, in: host)
        newer.disposeRegistration()
        XCTAssertTrue(GravityAnchorRegistry.registration(selector: selector) === older.anchorRegistration)
        XCTAssertTrue(GravityAnchorRegistry.owns(try XCTUnwrap(older.anchorRegistration)))
    }

    @MainActor func testSelectorIsExactAndChangingItDisposesOldToken() throws {
        let (window, host) = host()
        defer { window.isHidden = true; window.rootViewController = nil }
        let selector = UUID().uuidString + "a"
        let anchor = insert(selector, in: host)
        let old = try XCTUnwrap(anchor.anchorRegistration)
        XCTAssertNil(GravityAnchorRegistry.registration(selector: selector.uppercased()))
        anchor.selector += "b"
        let current = try XCTUnwrap(anchor.anchorRegistration)
        XCTAssertNotEqual(old.id, current.id)
        XCTAssertTrue(old.isDisposed)
        XCTAssertNil(GravityAnchorRegistry.registration(selector: selector))
        XCTAssertTrue(GravityAnchorRegistry.owns(current))
        XCTAssertFalse(current.hasFetched)
    }

    @MainActor func testDetachingAndReattachingPreservesOnceFlagAndToken() throws {
        let (window, host) = host()
        defer { window.isHidden = true; window.rootViewController = nil }
        let anchor = insert(UUID().uuidString, in: host)
        let registration = try XCTUnwrap(anchor.anchorRegistration)
        registration.hasFetched = true
        anchor.removeFromSuperview()
        XCTAssertFalse(registration.isCurrent)
        XCTAssertFalse(GravityAnchorRegistry.owns(registration))
        anchor.onReady()
        XCTAssertFalse(registration.isReady)
        host.view.addSubview(anchor)
        XCTAssertTrue(anchor.anchorRegistration === registration)
        XCTAssertTrue(registration.hasFetched)
        XCTAssertTrue(GravityAnchorRegistry.owns(registration))
    }

    @MainActor func testRegistrationDoesNotRetainHostAndDisposedCallbackIsInert() async throws {
        let (window, host) = host()
        defer { window.isHidden = true; window.rootViewController = nil }
        weak var weakAnchor: GravityAnchorView?
        let registration = try autoreleasepool { () throws -> GravityAnchorRegistration in
            let anchor = insert(UUID().uuidString, in: host)
            weakAnchor = anchor
            let registration = try XCTUnwrap(anchor.anchorRegistration)
            anchor.disposeRegistration()
            registration.onReady()
            XCTAssertFalse(registration.isReady)
            anchor.removeFromSuperview()
            return registration
        }
        XCTAssertNil(weakAnchor)
        XCTAssertNil(registration.view)
        await nextUIRun()
    }

    @MainActor func testMountedObservationDoesNotRetainRemovedAnchor() {
        let (window, host) = host()
        defer { window.isHidden = true; window.rootViewController = nil }
        weak var released: GravityAnchorView?
        autoreleasepool {
            let anchor = insert(UUID().uuidString, in: host)
            released = anchor
            anchor.removeFromSuperview()
        }
        XCTAssertNil(released)
    }

    @MainActor func testCoordinatesUseAnchorOwnWindowAndDoNotChangeChildLayoutOrAccessibility() throws {
        let (window, host) = host()
        defer { window.isHidden = true; window.rootViewController = nil }
        let anchor = insert(UUID().uuidString, in: host)
        let button = UIButton(frame: CGRect(x: 10, y: 8, width: 80, height: 28))
        button.setTitle("Host action", for: .normal)
        button.accessibilityLabel = "Host action"
        anchor.addSubview(button)
        let registration = try XCTUnwrap(anchor.anchorRegistration)
        XCTAssertTrue(registration.controller === host)
        XCTAssertEqual(registration.windowRect, anchor.convert(anchor.bounds, to: window).intersection(window.bounds.inset(by: window.safeAreaInsets)))
        XCTAssertEqual(button.frame, CGRect(x: 10, y: 8, width: 80, height: 28))
        XCTAssertEqual(button.accessibilityLabel, "Host action")
        XCTAssertTrue(button.isUserInteractionEnabled)
        XCTAssertFalse(anchor.isAccessibilityElement)
    }

    @MainActor func testCoveredHostCannotSupplyCurrentAnchor() throws {
        // Package tests have no hosted UIApplication scene. Drive UIKit's
        // controller ownership state directly; hosted suites cover transitions.
        let host = AnchorRouteHost()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let anchor = insert(UUID().uuidString, in: host)
        let registration = try XCTUnwrap(anchor.anchorRegistration)
        XCTAssertTrue(registration.isCurrent)
        host.cover = UIViewController()
        XCTAssertFalse(registration.isCurrent)
        XCTAssertNil(registration.windowRect)
        host.cover = nil
        XCTAssertTrue(registration.isCurrent)
    }

    @MainActor func testIdentityChangeResetsOnceFlagWithoutStartingSecondPendingFetch() throws {
        let (window, host) = host()
        defer { window.isHidden = true; window.rootViewController = nil }
        let anchor = insert(UUID().uuidString, in: host)
        let registration = try XCTUnwrap(anchor.anchorRegistration)
        registration.hasFetched = true
        registration.beginFetch()
        registration.beginFetch()
        registration.identityChanged()
        XCTAssertFalse(registration.hasFetched)
        XCTAssertTrue(registration.inFlight)
        registration.endFetch()
        XCTAssertTrue(registration.inFlight)
        registration.endFetch()
        XCTAssertFalse(registration.inFlight)
        XCTAssertTrue(registration.hasFetched)
    }

    @MainActor func testMountDoesNotFetchAndReadyWaitsForNextLayout() async throws {
        let fixture = TemporarySDKFixture(apiKey: "anchor-ready", section: "anchor-ready")
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "anchor-ready-user", sessionId: "anchor-ready-session")
        let (window, host) = host()
        defer { window.isHidden = true; window.rootViewController = nil }
        let selector = UUID().uuidString
        let anchor = insert(selector, in: host)
        let registration = try XCTUnwrap(anchor.anchorRegistration)
        await nextUIRun()
        XCTAssertFalse(registration.hasFetched)
        XCTAssertTrue(server.recorded.isEmpty)
        anchor.onReady()
        anchor.onReady()
        XCTAssertFalse(registration.hasFetched)
        let context = PageContext(type: .other, data: [], location: "/latest")
        anchor.initialize(pageContext: context)
        _ = await server.waitFor(1)
        XCTAssertTrue(registration.hasFetched)
        anchor.onReady()
        await nextUIRun()
        let requests = server.recorded.filter { $0.path.hasSuffix("/choose") }
        XCTAssertEqual(requests.count, 1)
        let data = try XCTUnwrap((requests.first?.body["data"] as? [[String: Any]])?.first)
        XCTAssertEqual(data["selector"] as? String, selector)
        XCTAssertEqual((requests.first?.body["ctx"] as? [String: Any])?["location"] as? String, "/latest")
    }

    @MainActor func testSwiftUIWrapperKeepsHostMeasuredSizeAndAccessibility() async throws {
        let selector = UUID().uuidString
        let root = GravityAnchorSwiftUIView(selector: selector) { _ in
            Button("Host button") {}.frame(width: 180, height: 60).accessibilityIdentifier("anchor-host-button")
        }
        let controller = UIHostingController(rootView: root)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        await nextUIRun()
        let registration = try XCTUnwrap(GravityAnchorRegistry.registration(selector: selector))
        let size = try XCTUnwrap(registration.windowRect).size
        XCTAssertEqual(size.width, 180, accuracy: 0.5)
        XCTAssertEqual(size.height, 60, accuracy: 0.5)
        XCTAssertFalse(try XCTUnwrap(registration.view).isUserInteractionEnabled)
        XCTAssertFalse(registration.hasFetched)
    }
}

private final class AnchorRouteHost: UIViewController {
    var cover: UIViewController?
    override var presentedViewController: UIViewController? { cover }
}


extension AnchorRegistrationTests {
    @MainActor func testHiddenAndFullyScrollClippedAnchorsHaveNoScreenRect() throws {
        let (window, controller) = host()
        defer { window.isHidden = true; window.rootViewController = nil }
        let scroll = UIScrollView(frame: CGRect(x: 20, y: 100, width: 150, height: 100))
        scroll.contentSize = CGSize(width: 150, height: 500)
        controller.view.addSubview(scroll)
        let anchor = GravityAnchorView(selector: UUID().uuidString)
        anchor.frame = CGRect(x: 0, y: 20, width: 100, height: 40)
        scroll.addSubview(anchor)
        let registration = try XCTUnwrap(anchor.anchorRegistration)
        XCTAssertNotNil(registration.windowRect)
        anchor.isHidden = true
        XCTAssertNil(registration.windowRect)
        anchor.isHidden = false
        scroll.alpha = 0
        XCTAssertNil(registration.windowRect)
        scroll.alpha = 1
        scroll.contentOffset.y = 100
        XCTAssertNil(registration.windowRect, "inside the window but outside the scroll viewport")
        scroll.contentOffset.y = 40
        XCTAssertNotNil(registration.windowRect, "a partially visible anchor remains eligible")
    }
    @MainActor func testContainingNavigationAndTabBarsClipAnchorVisibility() throws {
        let host = UIViewController()
        let nav = UINavigationController(rootViewController: host)
        let tabs = UITabBarController(); tabs.viewControllers = [nav]
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = tabs; window.makeKeyAndVisible(); window.layoutIfNeeded()
        defer { window.isHidden = true; window.rootViewController = nil }
        let anchor = GravityAnchorView(selector: UUID().uuidString)
        host.view.addSubview(anchor)
        let registration = try XCTUnwrap(anchor.anchorRegistration)
        let safe = host.view.safeAreaLayoutGuide.layoutFrame
        XCTAssertGreaterThan(safe.minY, 0)
        anchor.frame = CGRect(x: 50, y: safe.minY - 40, width: 100, height: 40)
        XCTAssertNil(registration.windowRect, "Anchor fully under navigation bar is not visible")
        anchor.frame.origin.y = safe.maxY
        XCTAssertNil(registration.windowRect, "Anchor fully under tab bar is not visible")
        anchor.frame.origin.y = safe.minY + 50
        XCTAssertNotNil(registration.windowRect)
    }

}
