import UIKit
@testable import GravitySDK

extension HostedPresentationTests {
    @MainActor static func coveredDismissal(_ root: UIViewController, _ server: RecordingServer,
                                           method: DeliveryMethod, result: String) async {
        cases += 1; events = []; prefix = UUID().uuidString + "-"
        let label = "covered dismissal \(method) \(result)"
        let fixture = TemporarySDKFixture()
        var resume: CheckedContinuation<CampaignContent?, Never>?
        let sdk = fixture.initialize(GravitySDK(apiKey: fixture.apiKey, section: fixture.section,
            gravityEventCallback: record, productViewBuilder: nil, productFilter: nil, uiSettings: nil,
            inAppPreparation: InAppPreparation { _, _ in await withCheckedContinuation { resume = $0 } },
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json"))))
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "local", sessionId: "session")
        let source = content("source", nil, method, server.url)
        let target = content("target", 1, method, server.url)
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "c", experienceId: "e", variationId: "v",
            decisionId: "d", contents: [source, target])])
        check(sdk.showBackendContent(root, source, campaign), label + " source accepted")
        let ready = await wait(5) { root.presentedViewController?.isBeingPresented == false
            && session(root.presentedViewController)?.hasFired == true }
        check(ready, label + " source visible")
        guard ready, let shown = root.presentedViewController,
              let presentation = (shown as? FormHostProviding)?.formOpening?.presentation else {
            await cleanup(root, sdk); return
        }
        if result != "dismissInApp" {
            click(shown, OnClickModel(action: .openStep, step: 1, closeOnClick: true))
            check(await wait { resume != nil }, label + " preparation pending")
        }
        let cover = UIViewController()
        cover.view.backgroundColor = .green
        cover.modalPresentationStyle = .overFullScreen
        shown.present(cover, animated: false)
        check(await wait { cover.presentingViewController === shown && !cover.isBeingPresented }, label + " app screen presented")
        if result == "dismissInApp" {
            var dismissed: Bool?
            sdk.dismissInApp(contentId: source.contentId) { dismissed = $0 }
            check(await wait { dismissed != nil }, label + " dismissal completed")
            check(dismissed == false, label + " covered dismissal refused")
        } else {
            let prepared: CampaignContent? = result == "nil" ? nil : result == "valid" ? target :
                CampaignContent(contentId: target.contentId, deliveryMethod: method, contentType: "native", step: 1,
                    variables: Variables(elements: [Element(type: .productsContainer)]))
            resume?.resume(returning: prepared); resume = nil
        }
        await pause(0.7)
        check(shown.presentedViewController === cover && cover.presentingViewController === shown, label + " app screen stays")
        check(root.presentedViewController === shown && presentation.isOpen, label + " SDK window remains open")
        check(!events.contains("close:source"), label + " no close callback while covered")
        check(!paths(server).contains("/close/source"), label + " no close request while covered")
        if cover.presentingViewController != nil {
            await withCheckedContinuation { continuation in cover.dismiss(animated: false) { continuation.resume() } }
        }
        var dismissed: Bool?
        sdk.dismissInApp(contentId: source.contentId) { dismissed = $0 }
        check(await wait(5) { dismissed != nil }, label + " uncovered dismissal completed")
        check(dismissed == true && !presentation.isOpen && root.presentedViewController == nil, label + " SDK closes after uncover")
        check(await wait { events.filter { $0 == "close:source" }.count == 1
            && paths(server).filter { $0 == "/close/source" }.count == 1 }, label + " one close after uncover")
        await cleanup(root, sdk)
        withExtendedLifetime(fixture) {}
    }

    /// The button closes the sheet and the app opens its own browser over it.
    @MainActor static func appScreenOverClosingSheet(_ root: UIViewController, _ server: RecordingServer) async {
        for (animated, closesAll) in [(true, false), (false, false), (true, true)] {
            cases += 1; events = []
            let label = "app screen over closing sheet animated=\(animated) closesAll=\(closesAll)"
            let browser = UIViewController()
            browser.view.backgroundColor = .green
            browser.modalPresentationStyle = .fullScreen
            let sdk = sdk(server, callback: { event in
                record(event)
                if event is FollowUrlEvent { root.presentedViewController?.present(browser, animated: animated) }
            })
            let source = content("source", nil, .bottomSheet, server.url)
            let campaign = Campaign(payload: [CampaignVariation(campaignId: "c", experienceId: "e", variationId: "v",
                decisionId: "d", contents: [source])])
            check(sdk.showBackendContent(root, source, campaign), label + " source accepted")
            let ready = await wait(5) { session(root.presentedViewController)?.hasFired == true }
            check(ready, label + " source visible")
            guard ready, let shown = root.presentedViewController else { await cleanup(root, sdk); continue }
            check(drawsSheet(shown), label + " sheet drawn")
            click(shown, OnClickModel(action: .followUrl, url: "https://example.com", type: .webview, closeOnClick: true))
            await pause(1.2)
            check(browser.presentingViewController != nil && !browser.isBeingDismissed, label + " app screen stays")
            check(events.filter { $0 == "close:source" }.count == 1, label + " close reported at once")
            if closesAll { root.dismiss(animated: animated) } else { browser.dismiss(animated: animated) }
            var drawnAgain = false
            check(await wait {
                drawnAgain = drawnAgain || drawsSheet(shown)
                return root.presentedViewController == nil
            }, label + " sheet leaves with it")
            check(!drawnAgain, label + " closed sheet not drawn again")
            await pause(0.4)
            check(events.filter { $0 == "close:source" }.count == 1, label + " one close")
            await cleanup(root, sdk)
        }
    }

    /// Only an open sheet has its scroll view. SwiftUI updates a covered host once it is back in the window.
    @MainActor private static func drawsSheet(_ host: UIViewController) -> Bool {
        func find(_ view: UIView) -> Bool { view is UIScrollView || view.subviews.contains(where: find) }
        guard let view = host.viewIfLoaded, view.window != nil else { return false }
        return find(view)
    }
}
