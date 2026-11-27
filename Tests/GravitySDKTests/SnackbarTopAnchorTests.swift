import XCTest
import UIKit
import SwiftUI
@testable import GravitySDK

final class SnackbarTopAnchorTests: XCTestCase {
    @MainActor func testPlainControllerUsesSafeArea() {
        let controller = UIViewController()
        XCTAssertNil(SnackbarTopAnchor.visibleNavigationBar(in: controller))
        assertSafeAreaAnchor(controller)
    }

    @MainActor func testNavigationControllerTargetUsesItsBar() {
        let navigation = UINavigationController(rootViewController: UIViewController())
        let window = show(navigation)
        defer { window.isHidden = true }

        XCTAssertTrue(SnackbarTopAnchor.visibleNavigationBar(in: navigation) === navigation.navigationBar)
        let constraint = UIView().topAnchor.constraint(equalTo: SnackbarTopAnchor.anchor(for: navigation, in: navigation.view))
        XCTAssertTrue(constraint.secondItem === navigation.navigationBar)
        XCTAssertEqual(constraint.secondAttribute, .bottom)
    }

    @MainActor func testChildNavigationStackIsFound() {
        let host = UIHostingController(rootView: Text("Host"))
        let navigation = UINavigationController(rootViewController: UIViewController())
        host.addChild(navigation)
        host.view.addSubview(navigation.view)
        navigation.didMove(toParent: host)
        let window = show(host)
        defer { window.isHidden = true }

        XCTAssertTrue(SnackbarTopAnchor.visibleNavigationBar(in: host) === navigation.navigationBar)
    }

    @MainActor func testHiddenBarFallsBackToSafeArea() {
        let navigation = UINavigationController(rootViewController: UIViewController())
        let window = show(navigation)
        defer { window.isHidden = true }
        navigation.setNavigationBarHidden(true, animated: false)

        XCTAssertNil(SnackbarTopAnchor.visibleNavigationBar(in: navigation))
        assertSafeAreaAnchor(navigation)
    }

    @MainActor func testHiddenOrDetachedNavigationBarIsNotUsed() {
        let navigation = UINavigationController(rootViewController: UIViewController())
        XCTAssertNil(SnackbarTopAnchor.visibleNavigationBar(in: navigation))
        let window = show(navigation)
        defer { window.isHidden = true }
        navigation.navigationBar.isHidden = true
        XCTAssertNil(SnackbarTopAnchor.visibleNavigationBar(in: navigation))
    }

    @MainActor func testLargeTitleUsesLiveBarAnchor() {
        let root = UIViewController()
        root.title = "Large title"
        let navigation = UINavigationController(rootViewController: root)
        navigation.navigationBar.prefersLargeTitles = true
        let window = show(navigation)
        defer { window.isHidden = true }
        let marker = UIView()
        navigation.view.addSubview(marker)
        marker.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            marker.topAnchor.constraint(equalTo: SnackbarTopAnchor.anchor(for: navigation, in: navigation.view), constant: 8),
            marker.leftAnchor.constraint(equalTo: navigation.view.leftAnchor),
            marker.widthAnchor.constraint(equalToConstant: 1), marker.heightAnchor.constraint(equalToConstant: 1)
        ])
        navigation.view.layoutIfNeeded()
        XCTAssertEqual(marker.frame.minY, navigation.navigationBar.frame.maxY + 8, accuracy: 0.5)
        navigation.navigationBar.prefersLargeTitles = false
        navigation.view.setNeedsLayout()
        navigation.view.layoutIfNeeded()
        XCTAssertEqual(marker.frame.minY, navigation.navigationBar.frame.maxY + 8, accuracy: 0.5)
    }

    @MainActor func testSelectedTabNavigationBarIsFound() {
        let first = UINavigationController(rootViewController: UIViewController())
        let selected = UINavigationController(rootViewController: UIViewController())
        let tabs = UITabBarController()
        tabs.viewControllers = [first, selected]
        tabs.selectedIndex = 1
        let window = show(tabs)
        defer { window.isHidden = true }
        XCTAssertTrue(SnackbarTopAnchor.visibleNavigationBar(in: tabs) === selected.navigationBar)
    }

    @MainActor private func show(_ controller: UIViewController) -> UIWindow {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        controller.view.layoutIfNeeded()
        return window
    }

    @MainActor private func assertSafeAreaAnchor(_ controller: UIViewController, file: StaticString = #filePath, line: UInt = #line) {
        let constraint = UIView().topAnchor.constraint(equalTo: SnackbarTopAnchor.anchor(for: controller, in: controller.view))
        XCTAssertTrue(constraint.secondItem === controller.view.safeAreaLayoutGuide, file: file, line: line)
        XCTAssertEqual(constraint.secondAttribute, .top, file: file, line: line)
    }
}
