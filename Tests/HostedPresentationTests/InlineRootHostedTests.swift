import SwiftUI
import UIKit
@testable import GravitySDK

extension HostedPresentationTests {
    static func inlineRoot(_ root: UIViewController, _ server: RecordingServer) async throws {
        for placement in ["uikit", "swiftui", "list"] {
            cases += 1
            server.reset(); events = []
            var selected: ContentImpressionEvent?
            let sdk = sdk(server) { event in
                record(event)
                if let event = event as? ContentImpressionEvent, event.content.step == nil { selected = event }
            }
            sdk.setUser(userId: "inline-root", sessionId: "inline-root-session")
            var first = contentJSON("root", nil, .modal, server.url)
            first["deliveryMethod"] = "inline"
            first["templateSystemName"] = "inline-1"
            var variables = first["variables"] as! [String: Any]
            variables["onVisibleImpression"] = ["action": "visible_impression"]
            variables["frameUI"] = ["container": ["style": ["size": ["width": 200, "height": 100]]]]
            variables["elements"] = [["type": "text", "text": "Inline root", "onClick": ["action": "open_step", "step": 1]]]
            first["variables"] = variables
            let contents = [first, contentJSON("one", 1, .bottomSheet, server.url),
                contentJSON("two", 2, .modal, server.url), contentJSON("three", 3, .fullScreen, server.url),
                contentJSON("four", 4, .bottomSheet, server.url)]
            server.reset(content: [["payload": [["campaignId": "inline-campaign", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": contents]]]])
            let page = PageContext(type: .other, data: [], location: "/inline-root")
            let host: UIViewController
            let inline: UIView
            if placement == "swiftui" {
                let controller = UIHostingController(rootView: GravityInlineSwiftUIView(selector: "inline-root", pageContext: page))
                host = controller; inline = controller.view
            } else {
                host = UIViewController()
                if placement == "uikit" {
                    let view = GravityInlineView(selector: "inline-root"); view.initialize(pageContext: page); inline = view
                } else {
                    let view = GravityInlineListView(groupSelector: "inline-root"); view.initialize(pageContext: page); inline = view
                }
                host.view.addSubview(inline)
                inline.frame = CGRect(x: 20, y: 100, width: 200, height: 100)
            }
            root.addChild(host); root.view.addSubview(host.view); host.view.frame = root.view.bounds; host.didMove(toParent: root)
            defer { host.willMove(toParent: nil); host.view.removeFromSuperview(); host.removeFromParent() }
            check(await wait { selected != nil }, placement + " renders the unnumbered root")
            guard let selected else { continue }
            check(events.filter { $0 == "impression:root" }.count == 1, placement + " initial root impression")
            let action = selected.content.variables?.elements?.first?.onClick
            check(action?.action == .openStep && action?.step == 1, placement + " root action opens step one")
            guard let action else { continue }
            sdk.onClickHandler(onClickModel: action, content: selected.content, campaign: selected.campaign, viewController: host, pageContext: page)
            var previous: UIViewController?
            for (index, name) in ["one", "two", "three", "four"].enumerated() {
                check(await wait { id(host.presentedViewController) == name }, placement + " presents " + name)
                guard let presented = host.presentedViewController else { break }
                check(presented.presentedViewController == nil, placement + " has only one presented window " + name)
                if let previous { check(previous.view.window == nil && previous.presentingViewController == nil, placement + " previous window detached " + name) }
                check(inline.window != nil, placement + " inline remains mounted " + name)
                await pause(0.4)
                if index < 3 { click(presented, OnClickModel(action: .openStep, step: index + 2)) }
                else { click(presented, OnClickModel(action: .close)) }
                previous = presented
            }
            check(await wait { host.presentedViewController == nil }, placement + " final close leaves inline")
            check(inline.window != nil, placement + " root remains after close")
            check(server.recorded.filter { $0.path == "/choose" }.count == 1, placement + " no root reload during chain")
            if placement == "list" { check(events.filter { $0 == "impression:root" }.count == 1, placement + " root impression stays once") }
            check(events.filter { $0 == "visible:root" }.count == 1, placement + " root visible impression stays once")
            check(events.filter { $0.hasPrefix("close:") } == ["close:four"], placement + " chain closes once at the last window")
            await cleanup(host, sdk)
        }
    }
}
