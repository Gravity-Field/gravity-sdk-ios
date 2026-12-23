import UIKit
@testable import GravitySDK

extension HostedPresentationTests {
    /// Real application and scene states: a variation that is empty on purpose is counted once,
    /// without a window, and only while the app is active.
    static func emptyVariation(_ root: UIViewController, _ server: RecordingServer) async {
        cases += 1
        let label = "empty variation"
        log("START " + label)
        server.reset(); events = []
        let sdk = sdk(server)
        var content = contentJSON("a", nil, .bottomSheet, server.url)
        content["variables"] = ["onVisibleImpression": ["action": "visible_impression"]]
        let campaign = prefix + "campaign-a", contents = [content]
        server.setResponseHandler { request in
            let user: [String: Any] = ["uid": "hosted-uid", "ses": "hosted-ses"]
            if request.path.hasSuffix("/visit") || request.path.hasSuffix("/event") {
                return .init(json: ["user": user, "campaigns": [["campaignId": campaign, "priority": 1]]])
            }
            return .init(json: ["user": user, "data": [["payload": [["campaignId": campaign, "experienceId": "e",
                "variationId": "v", "decisionId": "d", "contents": contents]]]]])
        }
        func chooses() -> Int { server.recorded.filter { $0.path.hasSuffix("/choose") }.count }
        let page = PageContext(type: .other, data: [], location: "/empty-variation")

        UIApplication.shared.perform(NSSelectorFromString("suspend"))
        check(await wait(5) { UIApplication.shared.applicationState == .background }, label + " app is in the background")
        await sdk.trackViewTask(pageContext: page, viewController: root)?.value
        check(chooses() == 1, label + " was chosen in the background (\(chooses()))")
        // The driver brings the app back after this request.
        try? "resume".write(to: directory.appendingPathComponent("background-request"), atomically: true, encoding: .utf8)
        check(await wait(8) { root.view.window?.windowScene?.activationState == .foregroundActive }, label + " app is active again")
        await pause(0.5)
        check(paths(server).isEmpty, label + " sends nothing from the background \(paths(server))")

        await sdk.triggerEventTask(events: [], pageContext: page, viewController: root)?.value
        _ = await wait(5) { !paths(server).isEmpty && sdk.visibleImpressionDelivery.store?.entries.isEmpty == true }
        await pause(0.5)
        check(chooses() == 2, label + " was chosen by the next entry (\(chooses()))")
        check(paths(server) == ["/visible/a"], label + " sends one visible impression \(paths(server))")
        check(events == ["load:a", "load:a"], label + " only load callbacks \(events)")
        check(root.presentedViewController == nil, label + " opens no window")
        await cleanup(root, sdk)
    }
}
