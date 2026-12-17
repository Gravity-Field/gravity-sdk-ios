import SwiftUI
import UIKit
@testable import GravitySDK

extension HostedPresentationTests {
    static func inlineImpressions(_ root: UIViewController, _ server: RecordingServer) async throws {
        guard let window = root.view.window else { check(false, "Missing inline impression window"); return }
        defer { window.rootViewController = root; window.makeKeyAndVisible() }
        for placement in ["uikit", "swiftui"] {
            cases += 1
            server.reset(); events = []
            let sdk = sdk(server)
            sdk.setUser(userId: "inline-impressions", sessionId: "inline-session")
            var wireRoot = contentJSON("root", nil, .modal, server.url)
            wireRoot["deliveryMethod"] = "inline"
            wireRoot["templateSystemName"] = "inline-1"
            var variables = wireRoot["variables"] as! [String: Any]
            variables["frameUI"] = ["container": ["style": ["size": ["width": 200, "height": 100]]]]
            wireRoot["variables"] = variables
            let campaignJSON: [String: Any] = ["payload": [["campaignId": "impressions", "experienceId": "e", "variationId": "v", "decisionId": "d",
                "contents": [wireRoot, contentJSON("cover", 1, .fullScreen, server.url)]]]]
            server.reset(content: [campaignJSON])
            let campaign = try JSONDecoder().decode(Campaign.self, from: JSONSerialization.data(withJSONObject: campaignJSON))
            let page = PageContext(type: .other, data: [], location: "/impression")
            let host: UIViewController
            let update: (PageContext) -> Void
            if placement == "swiftui" {
                let controller = UIHostingController(rootView: GravityInlineSwiftUIView(selector: "impression", pageContext: page))
                host = controller
                update = { controller.rootView = GravityInlineSwiftUIView(selector: "impression", pageContext: $0) }
            } else {
                host = UIViewController()
                let inline = GravityInlineView(selector: "impression")
                inline.initialize(pageContext: page)
                inline.frame = CGRect(x: 20, y: 140, width: 200, height: 100)
                host.view.addSubview(inline)
                update = { inline.initialize(pageContext: $0) }
            }
            let navigation = UINavigationController(rootViewController: host)
            let tabs = UITabBarController(); tabs.viewControllers = [navigation, UIViewController()]
            window.rootViewController = tabs; window.makeKeyAndVisible()
            func impressionCount() -> Int { events.filter { $0 == "impression:root" }.count }
            func wireCount() -> Int { server.recorded.filter { $0.path == "/impression/" + prefix + "root" }.count }
            func checkOnce(_ action: String, expected: Int = 1) async {
                _ = await wait { wireCount() >= expected }
                await pause(0.2)
                check(impressionCount() == expected, placement + " " + action + " callback once per load: \(impressionCount())")
                check(wireCount() == expected, placement + " " + action + " wire once per load: \(wireCount())")
            }
            check(await wait { impressionCount() == 1 }, placement + " first appearance counts")
            await checkOnce("first appearance")
            update(page)
            await checkOnce("equivalent initialize")
            sdk.onClickHandler(onClickModel: OnClickModel(action: .openStep, step: 1), content: campaign.firstRootContent()!, campaign: campaign, viewController: host)
            check(await wait { id(tabs.presentedViewController) == "cover" }, placement + " SDK fullscreen opens")
            await pause(0.5)
            if let cover = tabs.presentedViewController { click(cover, OnClickModel(action: .close)) }
            check(await wait { tabs.presentedViewController == nil }, placement + " SDK fullscreen closes")
            await checkOnce("SDK fullscreen dismissal")
            let cover = UIViewController(); cover.modalPresentationStyle = .fullScreen
            host.present(cover, animated: true); await pause(0.6)
            await withCheckedContinuation { continuation in cover.dismiss(animated: true) { continuation.resume() } }
            await checkOnce("host fullscreen dismissal")
            tabs.selectedIndex = 1; await pause(0.2); tabs.selectedIndex = 0; await pause(0.2)
            await checkOnce("tab return")
            navigation.pushViewController(UIViewController(), animated: true); await pause(0.5)
            navigation.popViewController(animated: true); await pause(0.5)
            await checkOnce("navigation return")
            check(events.filter { $0 == "visible:root" }.count == 1, placement + " visible timing remains once")
            check(server.recorded.filter { $0.path == "/choose" }.count == 1, placement + " retained load does not refetch")

            // Finish a genuine new load while a navigation transition hides the placement.
            server.holdNextResponse()
            update(PageContext(type: .other, data: [], location: "/new-impression"))
            check(await wait { server.recorded.filter { $0.path == "/choose" }.count == 2 }, placement + " changed context starts new load")
            navigation.pushViewController(UIViewController(), animated: true); await pause(0.5)
            server.releaseHeldResponses()
            check(await wait { events.filter { $0 == "load:root" }.count == 2 }, placement + " new response completes offscreen")
            navigation.popViewController(animated: true); await pause(0.5)
            await checkOnce("offscreen completion then navigation return", expected: 2)
            update(PageContext(type: .other, data: [], location: "/new-impression"))
            await checkOnce("repeated initialize after new load", expected: 2)
            await cleanup(tabs, sdk)
        }
    }
}
