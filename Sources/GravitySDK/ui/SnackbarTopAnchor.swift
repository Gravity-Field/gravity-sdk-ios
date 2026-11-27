import UIKit

@MainActor
enum SnackbarTopAnchor {
    static func visibleNavigationBar(in viewController: UIViewController) -> UINavigationBar? {
        visibleNavigationBar(in: viewController, depth: 0)
    }

    static func anchor(for viewController: UIViewController, in view: UIView) -> NSLayoutYAxisAnchor {
        visibleNavigationBar(in: viewController)?.bottomAnchor ?? view.safeAreaLayoutGuide.topAnchor
    }

    private static func visibleNavigationBar(in viewController: UIViewController, depth: Int) -> UINavigationBar? {
        guard depth <= 8 else { return nil }
        if let navigation = viewController as? UINavigationController,
           !navigation.isNavigationBarHidden,
           !navigation.navigationBar.isHidden,
           navigation.navigationBar.window != nil {
            return navigation.navigationBar
        }

        let selected = (viewController as? UITabBarController)?.selectedViewController
            ?? (viewController as? UINavigationController)?.topViewController
        let children = [selected].compactMap { $0 } + viewController.children.filter { $0 !== selected }
        for child in children {
            if let bar = visibleNavigationBar(in: child, depth: depth + 1) { return bar }
        }
        return nil
    }
}
