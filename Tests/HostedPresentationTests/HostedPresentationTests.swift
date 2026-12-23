import Foundation
import Combine
import SwiftUI
import UIKit
@testable import GravitySDK

/// Runs in an application process: unlike package XCTest, UIKit completes real
/// presentation/dismissal transitions and SwiftUI receives cover/uncover events.
@MainActor enum HostedPresentationTests {
    static var started = false
    static var failures: [String] = []
    static var cases = 0
    static var events: [String] = []
    static var lines: [String] = []
    static var prefix = ""
    static func paths(_ server: RecordingServer) -> [String] {
        server.recorded.map(\.path).filter { $0.contains(prefix) }.map { $0.replacingOccurrences(of: prefix, with: "") }
    }
    static func recordContent(_ kind: String, _ id: String) {
        guard id.hasPrefix(prefix) else { return }
        events.append(kind + ":" + id.dropFirst(prefix.count))
    }
    static let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    static let methods: [DeliveryMethod] = [.modal, .fullScreen, .bottomSheet]

    static func log(_ message: String) {
        lines.append("\(Date().timeIntervalSince1970) " + message)
        try? lines.joined(separator: "\n").write(to: directory.appendingPathComponent("hosted.log"), atomically: true, encoding: .utf8)
    }
    static func check(_ condition: Bool, _ message: String) {
        if !condition { failures.append(message) }
        log("\(condition ? "PASS" : "FAIL") \(message)")
    }
    static func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    static func wait(_ seconds: Double = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { await pause(0.02) }
        return condition()
    }
    static func record(_ event: TrackingEvent) {
        switch event {
        case let e as ContentImpressionEvent: recordContent("impression", e.content.contentId)
        case let e as ContentVisibleImpressionEvent: recordContent("visible", e.content.contentId)
        case let e as ContentCloseEvent: recordContent("close", e.content.contentId)
        case let e as ContentLoadEvent: recordContent("load", e.content.contentId)
        default: events.append(String(describing: type(of: event)))
        }
    }
    static func content(_ id: String, _ step: Int?, _ method: DeliveryMethod, _ base: String) -> CampaignContent {
        let id = prefix + id
        return CampaignContent(contentId: id, templateSystemName: method == .snackBar ? .snackbar1 : nil,
            deliveryMethod: method, contentType: "native", step: step,
            variables: Variables(frameUI: FrameUI(container: Container()),
                elements: [Element(type: .text, text: "Hosted step \(id)")],
                onImpression: ContentActionModel(action: .impression), onClose: ContentActionModel(action: .close)),
            events: [Event(type: .impression, urls: [base + "/impression/" + id]),
                Event(type: .visibleImpression, urls: [base + "/visible/" + id]),
                Event(type: .close, urls: [base + "/close/" + id]),
                Event(type: .openStep, urls: [base + "/openStep/" + id])])
    }
    static func id(_ host: UIViewController?) -> String? {
        if let h = host as? UIHostingController<GravityModalContent> { return String(h.rootView.content.contentId.dropFirst(prefix.count)) }
        if let h = host as? UIHostingController<GravityFullScreenContent> { return String(h.rootView.content.contentId.dropFirst(prefix.count)) }
        if let h = host as? UIHostingController<GravityBottomSheetContent> { return String(h.rootView.content.contentId.dropFirst(prefix.count)) }
        if let h = host as? UIHostingController<GravitySnackbarContent> { return String(h.rootView.content.contentId.dropFirst(prefix.count)) }
        return nil
    }
    static func session(_ host: UIViewController?) -> ModalImpressionSession? {
        if let h = host as? UIHostingController<GravityModalContent> { return h.rootView.impressionSession }
        if let h = host as? UIHostingController<GravityFullScreenContent> { return h.rootView.impressionSession }
        if let h = host as? UIHostingController<GravityBottomSheetContent> { return h.rootView.impressionSession }
        if let h = host as? UIHostingController<GravitySnackbarContent> { return h.rootView.impressionSession }
        return nil
    }
    static func click(_ host: UIViewController, _ action: OnClickModel) {
        if let h = host as? UIHostingController<GravityModalContent> { h.rootView.onClickCallback(action) }
        if let h = host as? UIHostingController<GravityFullScreenContent> { h.rootView.onClickCallback(action) }
        if let h = host as? UIHostingController<GravityBottomSheetContent> { h.rootView.onClickCallback(action) }
        if let h = host as? UIHostingController<GravitySnackbarContent> { h.rootView.onClickCallback(action) }
    }
    static func target(_ root: UIViewController, _ method: DeliveryMethod) -> UIViewController? {
        method == .snackBar ? root.children.first(where: { id($0) != nil }) : root.presentedViewController
    }
    static func sdk(_ server: RecordingServer, callback: GravityEventCallback? = nil) -> GravitySDK {
        prefix = UUID().uuidString + "-"
        let store = VisibleImpressionStore(fileURL: directory.appendingPathComponent(UUID().uuidString + ".json"))
        let sdk = GravitySDK(apiKey: "hosted-test", section: "hosted-test", gravityEventCallback: callback ?? record,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil, visibleImpressionStore: store)
        GravitySDK.initialize(sdk)
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        return sdk
    }
    static func cleanup(_ root: UIViewController, _ sdk: GravitySDK) async {
        for host in root.children where id(host) != nil {
            if let contentId = id(host) { sdk.dismissInApp(contentId: prefix + contentId) }
        }
        if root.presentedViewController != nil {
            await withCheckedContinuation { continuation in root.dismiss(animated: false) { continuation.resume() } }
        }
        await pause(0.15)
    }

    static func step(_ root: UIViewController, _ server: RecordingServer, from: DeliveryMethod,
                     to: DeliveryMethod, close: Bool) async {
        cases += 1
        let label = "step \(from)->\(to) closeOnClick=\(close)"
        log("START " + label)
        server.reset(); events = []
        let sdk = sdk(server)
        let first = content("first", nil, from, server.url)
        let second = content("second", 2, to, server.url)
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "step-campaign", experienceId: "e", variationId: "v", decisionId: "d", contents: [first, second])])
        let opening = sdk.makeModalImpressionSession(first, campaign)
        let acknowledgement = DispatchGroup()
        acknowledgement.enter()
        var released = false
        defer { if !released { acknowledgement.leave() } }
        server.setResponseHandler { request in
            .init(json: [:], sendAfter: request.path.contains("/visible/") ? acknowledgement : nil)
        }
        let request = sdk.presentationGate.beginRequest(location: "step", newScreen: true)
        guard let reservation = sdk.presentationGate.reserve(campaignId: "step-campaign", request: request) else {
            check(false, label + " initial reservation"); return
        }
        check(sdk.presentationGate.present(reservation, contentIds: [first.contentId, second.contentId]) {
            sdk.showBackendContent(root, first, campaign, impressionSession: opening)
        }, label + " reserved presentation")
        let ready = await wait { opening.hasFired && root.presentedViewController?.isBeingPresented == false && paths(server).count >= 2 }
        check(ready, label + " first appeared")
        await pause(0.2)
        guard let host = root.presentedViewController else { check(false, label + " missing first host"); return }
        click(host, OnClickModel(action: .openStep, step: 2, closeOnClick: close))
        // The next step replaces the current one regardless of closeOnClick, within one showing.
        let shown = await wait { id(target(root, to)) == "second" && events.contains("impression:second") }
        check(shown, label + " second appeared after physical dismissal")
        check(session(target(root, to)) === opening, label + " shared opening session")
        check(host.presentingViewController == nil, label + " first physically removed")
        if let next = target(root, to), id(next) == "second" {
            sdk.dismissInApp(contentId: prefix + "second")
            _ = await wait { events.contains("close:second") }
        }
        _ = await wait { paths(server).count >= 5 }
        await pause(0.3)
        let expected = ["impression:first", "visible:first", "impression:second", "close:second"]
        check(events == expected, label + " callbacks \(events)")
        let wirePaths = paths(server).sorted()
        check(wirePaths == ["/impression/first", "/visible/first", "/openStep/first", "/impression/second", "/close/second"].sorted(), label + " wire \(wirePaths)")
        let overlapping = sdk.presentationGate.beginRequest(location: "step", newScreen: false)
        let duplicate = sdk.presentationGate.reserve(campaignId: "step-campaign", request: overlapping)
        check(duplicate == nil, label + " opening protected until WRIMP acknowledgement")
        if let duplicate { sdk.presentationGate.cancel(duplicate) }
        acknowledgement.leave()
        released = true
        // Real acknowledgement must leave no stale campaign reservation.
        _ = await wait { sdk.visibleImpressionDelivery.store?.entries.isEmpty == true }
        let fresh = sdk.presentationGate.beginRequest(location: "after-step", newScreen: false)
        if let reservation = sdk.presentationGate.reserve(campaignId: "step-campaign", request: fresh) {
            sdk.presentationGate.cancel(reservation)
        } else { check(false, label + " gate stuck") }
        await cleanup(root, sdk)
    }

    static func cancellation(_ root: UIViewController, _ server: RecordingServer, reason: String) async {
        cases += 1
        let label = "cancel sheet step during dismissal: " + reason
        log("START " + label)
        server.reset(); events = []
        let sdk = sdk(server)
        let first = content("first", nil, .bottomSheet, server.url)
        let second = content("second", 2, .modal, server.url)
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "cancel-campaign", experienceId: "e", variationId: "v", decisionId: "d", contents: [first, second])])
        let acknowledgement = DispatchGroup()
        acknowledgement.enter()
        var released = false
        defer { if !released { acknowledgement.leave() } }
        server.setResponseHandler { request in
            .init(json: [:], sendAfter: request.path.contains("/visible/") ? acknowledgement : nil)
        }
        let initialRequest = sdk.presentationGate.beginRequest(location: "cancellation", newScreen: true)
        guard let initial = sdk.presentationGate.reserve(campaignId: "cancel-campaign", request: initialRequest) else {
            check(false, label + " initial reservation"); return
        }
        check(sdk.presentationGate.present(initial, contentIds: [first.contentId, second.contentId]) {
            sdk.showBackendContent(root, first, campaign)
        }, label + " reserved presentation")
        _ = await wait { session(root.presentedViewController)?.hasFired == true && paths(server).count >= 2 }
        await pause(0.2)
        let overlapping = sdk.presentationGate.beginRequest(location: "cancellation", newScreen: false)
        let duplicate = sdk.presentationGate.reserve(campaignId: "cancel-campaign", request: overlapping)
        check(duplicate == nil, label + " starts with an active protected reservation")
        if let duplicate { sdk.presentationGate.cancel(duplicate) }
        guard let host = root.presentedViewController else { check(false, label + " first missing"); return }
        var resignedDuringDismissal = false
        let startedDismissal = Date()
        let observer = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { _ in
            resignedDuringDismissal = host.presentingViewController != nil
                && Date().timeIntervalSince(startedDismissal) < 0.35
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        click(host, OnClickModel(action: .openStep, step: 2))
        if reason == "background" {
            try? "resume".write(to: directory.appendingPathComponent("background-request"), atomically: true, encoding: .utf8)
            // Test-host-only lifecycle control: simctl launching another app can
            // take longer than 0.35 s. This selector backgrounds the real app;
            // the driver relaunches it, and assertions verify the lifecycle.
            let suspend = NSSelectorFromString("suspend")
            check(UIApplication.shared.responds(to: suspend), label + " background control available")
            UIApplication.shared.perform(suspend)
            let inactive = await wait { UIApplication.shared.applicationState != .active }
            check(inactive, label + " app actually left foreground")
            check(resignedDuringDismissal, label + " resigned during the 0.35 second dismissal")
            _ = await wait(8) { UIApplication.shared.applicationState == .active }
        } else {
            await pause(0.1)
            check(host.presentingViewController != nil, label + " inside 0.35 second window")
            if reason == "user" { sdk.setUser(userId: "changed", sessionId: "changed") }
            if reason == "invalidation" { sdk.lockPresentation(); sdk.unlockPresentation() }
        }
        _ = await wait { root.presentedViewController == nil }
        await pause(0.2)
        log(label + " events=\(events) paths=\(paths(server)) state=\(UIApplication.shared.applicationState.rawValue)")
        check(root.presentedViewController == nil, label + " no second host (remaining=\(id(root.presentedViewController) ?? "none"))")
        check(!events.contains("impression:second"), label + " no second impression")
        acknowledgement.leave()
        released = true
        _ = await wait { sdk.visibleImpressionDelivery.store?.entries.isEmpty == true }
        let request = sdk.presentationGate.beginRequest(location: "recovery", newScreen: true)
        let reservation = sdk.presentationGate.reserve(campaignId: "cancel-campaign", request: request)
        check(reservation != nil, label + " gate released")
        if let reservation { sdk.presentationGate.cancel(reservation) }
        _ = sdk.showBackendContent(root, content("recovery", nil, .modal, server.url), Campaign())
        check(await wait { id(root.presentedViewController) == "recovery" }, label + " later presentation works")
        await cleanup(root, sdk)
    }

    static func cover(_ root: UIViewController, _ server: RecordingServer, method: DeliveryMethod) async {
        cases += 1
        let label = "cover/uncover " + String(describing: method)
        log("START " + label)
        server.reset(); events = []
        let sdk = sdk(server)
        let value = content("covered", nil, method, server.url)
        _ = sdk.showBackendContent(root, value, Campaign())
        _ = await wait { session(root.presentedViewController)?.hasFired == true && paths(server).count >= 2 }
        await pause(0.2)
        guard let host = root.presentedViewController else { check(false, label + " missing host"); return }
        let cover = UIViewController()
        cover.view.backgroundColor = .green
        cover.modalPresentationStyle = .fullScreen
        await withCheckedContinuation { continuation in host.present(cover, animated: true) { continuation.resume() } }
        await withCheckedContinuation { continuation in cover.dismiss(animated: true) { continuation.resume() } }
        await pause(0.3)
        check(events.filter { $0 == "impression:covered" }.count == 1, label + " one impression callback")
        check(paths(server).filter { $0 == "/impression/covered" }.count == 1, label + " one impression URL")
        check(!events.contains("close:covered"), label + " cover is not a close")
        sdk.dismissInApp(contentId: prefix + "covered")
        _ = await wait { root.presentedViewController == nil && events.contains("close:covered") }
        _ = sdk.showBackendContent(root, value, Campaign())
        _ = await wait { events.filter { $0 == "visible:covered" }.count == 2 }
        check(events.filter { $0 == "impression:covered" }.count == 2, label + " reopening sends another impression")
        await cleanup(root, sdk)
    }

    static func contentJSON(_ id: String, _ step: Int?, _ method: DeliveryMethod, _ base: String) -> [String: Any] {
        let id = prefix + id
        let wire: String
        switch method {
        case .fullScreen: wire = "fullscreen"
        case .bottomSheet: wire = "bottom_sheet"
        case .snackBar: wire = "snackbar"
        default: wire = "modal"
        }
        var result: [String: Any] = ["contentId": id, "deliveryMethod": wire, "contentType": "native",
                "templateSystemName": "snackbar-1",
                "variables": ["frameUI": ["container": [String: Any](), "params": ["duration": 30]],
                              "elements": [["type": "text", "text": "Single \(id)"]],
                              "onImpression": ["action": "impression"], "onClose": ["action": "close"]],
                "events": [["type": "impression", "urls": [base + "/impression/" + id]],
                           ["type": "visible_impression", "urls": [base + "/visible/" + id]],
                           ["type": "close", "urls": [base + "/close/" + id]]]]
        if let step { result["step"] = step }
        return result
    }

    /// While an SDK in-app is open, automatic presentation skips any other campaign
    /// and the same campaign; after the in-app closes the next campaign is shown.
    static func single(_ root: UIViewController, _ server: RecordingServer, open: DeliveryMethod,
                       next: DeliveryMethod) async {
        cases += 1
        let label = "single \(open) then \(next)"
        log("START " + label)
        server.reset(); events = []
        let sdk = sdk(server)
        let campaignA = prefix + "campaign-a", campaignB = prefix + "campaign-b"
        let contents: [String: [[String: Any]]] = [
            campaignA: [contentJSON("a", nil, open, server.url)],
            campaignB: [contentJSON("b", nil, next, server.url)],
        ]
        let lock = NSLock()
        var chosen = campaignA
        func choose(_ campaign: String) { lock.lock(); chosen = campaign; lock.unlock() }
        server.setResponseHandler { request in
            let user: [String: Any] = ["uid": "hosted-uid", "ses": "hosted-ses"]
            if request.path.hasSuffix("/visit") || request.path.hasSuffix("/event") {
                lock.lock(); let campaign = chosen; lock.unlock()
                return .init(json: ["user": user, "campaigns": [["campaignId": campaign, "priority": 1]]])
            }
            if request.path.hasSuffix("/choose") {
                let campaign = (request.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String ?? ""
                return .init(json: ["user": user, "data": [["payload": [["campaignId": campaign, "experienceId": "e",
                    "variationId": "v", "decisionId": "d", "contents": contents[campaign] ?? []]]]]])
            }
            return .init(json: [:])
        }
        func chooses() -> Int { server.recorded.filter { $0.path.hasSuffix("/choose") }.count }
        func count(_ event: String) -> Int { events.filter { $0 == event }.count }
        let page = PageContext(type: .other, data: [], location: "/single")
        let trigger = [TriggerEvent(type: "single", name: "single", customProps: nil, eventTime: nil)]

        sdk.trackView(pageContext: page, viewController: root)
        let first = await wait(5) { id(root.presentedViewController) == "a" && root.presentedViewController?.isBeingPresented == false
            && events.contains("visible:a") && sdk.visibleImpressionDelivery.store?.entries.isEmpty == true }
        check(first, label + " first campaign shown and acknowledged")
        guard first, let shown = root.presentedViewController else { await cleanup(root, sdk); return }

        sdk.triggerEvent(events: trigger, pageContext: page, viewController: root)
        _ = await wait(5) { chooses() >= 2 }
        await pause(0.8)
        check(chooses() == 2, label + " same campaign was chosen again (\(chooses()))")
        check(root.presentedViewController === shown && shown.presentedViewController == nil,
              label + " same campaign skipped while open")

        choose(campaignB)
        // Without an explicit root, the SDK resolves its own shown modal as topmost.
        sdk.triggerEvent(events: trigger, pageContext: page)
        _ = await wait(5) { chooses() >= 3 }
        await pause(0.8)
        check(chooses() == 3, label + " different campaign was chosen (\(chooses()))")
        check(root.presentedViewController === shown && shown.presentedViewController == nil,
              label + " different campaign skipped while an in-app is open (top=\(id(shown.presentedViewController) ?? "none"))")
        check(count("impression:b") == 0 && !paths(server).contains("/impression/b"),
              label + " skipped campaign sends no impression \(events)")

        var result: Bool?
        sdk.dismissInApp(contentId: prefix + "a") { result = $0 }
        _ = await wait(5) { result != nil && root.presentedViewController == nil && events.contains("close:a") }
        check(result == true, label + " open in-app closed")
        await pause(0.3)
        sdk.triggerEvent(events: trigger, pageContext: page, viewController: root)
        let later = await wait(5) { next == .snackBar ? events.contains("impression:b")
            : id(root.presentedViewController) == "b" && events.contains("visible:b") }
        check(later, label + " next campaign shown after the in-app closed")
        for event in ["impression:a", "visible:a", "close:a", "impression:b"] {
            check(count(event) == 1, label + " exactly one \(event) in \(events)")
        }
        if next == .snackBar { sdk.dismissInApp(contentId: prefix + "b"); await pause(0.5) }
        await cleanup(root, sdk)
    }

    /// A visible snackbar skips another snackbar but not a modal, fullscreen or bottom sheet.
    static func snackbarOpen(_ root: UIViewController, _ server: RecordingServer, next: DeliveryMethod) async {
        cases += 1
        let label = "snackbar open then snackbar and \(next)"
        log("START " + label)
        server.reset(); events = []
        let sdk = sdk(server)
        let campaignA = prefix + "campaign-a", campaignB = prefix + "campaign-b", campaignC = prefix + "campaign-c"
        let contents: [String: [[String: Any]]] = [
            campaignA: [contentJSON("a", nil, .snackBar, server.url)],
            campaignB: [contentJSON("b", nil, .snackBar, server.url)],
            campaignC: [contentJSON("c", nil, next, server.url)],
        ]
        let lock = NSLock()
        var chosen = campaignA
        func choose(_ campaign: String) { lock.lock(); chosen = campaign; lock.unlock() }
        server.setResponseHandler { request in
            let user: [String: Any] = ["uid": "hosted-uid", "ses": "hosted-ses"]
            if request.path.hasSuffix("/visit") || request.path.hasSuffix("/event") {
                lock.lock(); let campaign = chosen; lock.unlock()
                return .init(json: ["user": user, "campaigns": [["campaignId": campaign, "priority": 1]]])
            }
            if request.path.hasSuffix("/choose") {
                let campaign = (request.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String ?? ""
                return .init(json: ["user": user, "data": [["payload": [["campaignId": campaign, "experienceId": "e",
                    "variationId": "v", "decisionId": "d", "contents": contents[campaign] ?? []]]]]])
            }
            return .init(json: [:])
        }
        func chooses() -> Int { server.recorded.filter { $0.path.hasSuffix("/choose") }.count }
        let page = PageContext(type: .other, data: [], location: "/snackbar-open")
        let trigger = [TriggerEvent(type: "single", name: "single", customProps: nil, eventTime: nil)]

        sdk.trackView(pageContext: page, viewController: root)
        let first = await wait(5) { events.contains("impression:a") }
        check(first, label + " first snackbar shown")
        guard first else { await cleanup(root, sdk); return }

        choose(campaignB)
        sdk.triggerEvent(events: trigger, pageContext: page, viewController: root)
        _ = await wait(5) { chooses() >= 2 }
        await pause(0.8)
        check(chooses() == 2, label + " second snackbar was chosen (\(chooses()))")
        check(!events.contains("impression:b"), label + " second snackbar skipped while one is visible \(events)")

        choose(campaignC)
        sdk.triggerEvent(events: trigger, pageContext: page, viewController: root)
        let shown = await wait(5) { id(root.presentedViewController) == "c" && events.contains("impression:c") }
        check(shown, label + " \(next) opens while a snackbar is visible")
        sdk.dismissInApp(contentId: prefix + "c")
        _ = await wait(5) { root.presentedViewController == nil }
        sdk.dismissInApp(contentId: prefix + "a")
        await pause(0.5)
        await cleanup(root, sdk)
    }

    static func tooltipCover(_ root: UIViewController, _ server: RecordingServer) async {
        cases += 1
        log("START tooltip idle tracking and route cover")
        server.reset(); events = []
        let sdk = sdk(server), selector = prefix + "anchor", contentId = prefix + "tooltip"
        let value: [String: Any] = ["contentId": contentId, "contentType": "native", "deliveryMethod": "tooltip",
            "variables": ["elements": [["type": "text", "text": "Hosted anchored tooltip"]],
                "onImpression": ["action": "impression"], "onClose": ["action": "close"]],
            "events": ["impression", "visible_impression", "close"].map { action in
                ["type": action, "urls": [server.url + "/" + action + "/" + contentId]] as [String: Any]
            }]
        server.reset(content: [["selector": selector, "payload": [["campaignId": contentId,
            "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [value]]]]])
        let anchor = GravityAnchorView(selector: selector)
        anchor.frame = CGRect(x: 120, y: 300, width: 100, height: 44); root.view.addSubview(anchor)
        defer { anchor.removeFromSuperview() }
        await sdk.fetchAnchorContent(selector: selector, viewController: root)
        _ = await wait { events.contains("visible:tooltip") }
        guard let overlay = root.view.window?.subviews.first(where: { $0.accessibilityIdentifier == "gravity.tooltip" }) else {
            check(false, "tooltip attached in hosted process"); return
        }
        await pause(0.4) // More than ten idle frames, so the display link is sleeping.
        let cover = UIViewController(); cover.modalPresentationStyle = .overFullScreen
        await withCheckedContinuation { continuation in root.present(cover, animated: false) { continuation.resume() } }
        _ = await wait(1) { overlay.isHidden }
        check(overlay.isHidden, "idle tooltip hides when an over-fullscreen route covers its host")
        await withCheckedContinuation { continuation in cover.dismiss(animated: false) { continuation.resume() } }
        _ = await wait(1) { !overlay.isHidden }
        check(!overlay.isHidden, "tooltip resumes after route returns")
        check(events.filter { $0 == "impression:tooltip" }.count == 1, "route return does not send another impression")
        check(!events.contains("close:tooltip"), "route cover and return are not close events")
        sdk.dismissInApp(contentId: contentId)
        _ = await wait { events.contains("close:tooltip") }
        await cleanup(root, sdk)
    }

    static func tooltipInsideModal(_ root: UIViewController, _ server: RecordingServer, method: DeliveryMethod) async {
        cases += 1
        let label = "tooltip anchor inside SDK \(method)"
        log("START " + label)
        server.reset(); events = []
        let sdk = sdk(server), modal = content("modal", nil, method, server.url)
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "modal", experienceId: "e", variationId: "v", decisionId: "d", contents: [modal])])
        check(sdk.showBackendContent(root, modal, campaign), label + " host attached")
        _ = await wait { events.contains("impression:modal") && root.presentedViewController?.isBeingPresented == false }
        guard let host = root.presentedViewController else { check(false, label + " host exists"); return }
        let selector = prefix + "anchor", tooltipId = prefix + "tooltip"
        let value: [String: Any] = ["contentId": tooltipId, "contentType": "native", "deliveryMethod": "tooltip",
            "variables": ["elements": [["type": "text", "text": "Blocked tooltip"]]]]
        server.reset(content: [["selector": selector, "payload": [["campaignId": tooltipId,
            "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [value]]]]])
        let anchor = GravityAnchorView(selector: selector)
        anchor.frame = CGRect(x: max(10, host.view.bounds.midX - 50), y: max(10, host.view.bounds.midY - 22), width: 100, height: 44)
        host.view.addSubview(anchor)
        await sdk.fetchAnchorContent(selector: selector, viewController: host)
        await pause(0.1)
        check(!events.contains("impression:tooltip"), label + " one-in-app gate rejects tooltip")
        sdk.dismissInApp(contentId: tooltipId)
        sdk.dismissInApp(contentId: modal.contentId)
        _ = await wait { root.presentedViewController == nil }
        anchor.removeFromSuperview()
        await cleanup(root, sdk)
    }

    static func unknownFormActions(_ root: UIViewController, _ server: RecordingServer, method: DeliveryMethod) async throws {
        cases += 1
        prefix = "form-unknown-\(method)-"
        let fixture = TemporarySDKFixture()
        var submissions = 0
        var closes = 0
        var rejectedStep: Int?
        let sdk = GravitySDK(apiKey: "test", section: "test", gravityEventCallback: {
            if $0 is ContentCloseEvent { closes += 1 }
        }, productViewBuilder: nil, productFilter: nil, uiSettings: nil,
            inAppPreparation: InAppPreparation { content, _ in content.step == rejectedStep ? nil : content },
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json")),
            formEventSchedule: { _ in submissions += 1 })
        fixture.initialize(sdk)
        let field = try FormDecoding.decode(Element.self, from: Data(#"{"type":"text-input","attributeName":"answer","required":true}"#.utf8))
        let contents = (0...4).map { number in
            CampaignContent(contentId: prefix + String(number), deliveryMethod: method, contentType: "native", step: number,
                variables: Variables(frameUI: FrameUI(container: Container()),
                    elements: [1, 3].contains(number) ? [field] : [Element(type: .text, text: "Thank you")],
                    onClose: ContentActionModel(action: .close)),
                events: [Event(type: .close, urls: [server.url + "/close/" + prefix]),
                    Event(type: .unknown("future"), urls: [server.url + "/unknown/" + prefix])])
        }
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "c", experienceId: "e", variationId: "v", decisionId: "d", contents: contents)])
        func opening() -> FormOpening? {
            if let host = root.presentedViewController as? UIHostingController<GravityModalContent> { return host.rootView.formOpening }
            if let host = root.presentedViewController as? UIHostingController<GravityBottomSheetContent> { return host.rootView.formOpening }
            if let host = root.presentedViewController as? UIHostingController<GravityFullScreenContent> { return host.rootView.formOpening }
            return nil
        }
        func go(_ step: Int) async {
            guard let controller = root.presentedViewController else { check(false, prefix + "missing source"); return }
            click(controller, OnClickModel(action: .openStep, step: step, closeOnClick: false))
            check(await wait { opening()?.content.step == step }, prefix + "ordinary step \(step)")
            await pause(0.4)
        }
        func protect() async {
            guard let controller = root.presentedViewController, let form = opening() else { check(false, prefix + "missing protected form"); return }
            let answers = form.session.state
            click(controller, OnClickModel(action: .unknown("future")))
            await pause(0.1)
            check(root.presentedViewController === controller && form.presentation?.isOpen == true,
                prefix + "unknown tap stays on step \(form.content.step ?? -1)")
            check(form.session.state == answers, prefix + "answers survive")
        }
        func submit(_ target: Int) async throws {
            guard let controller = root.presentedViewController else { check(false, prefix + "missing submit source"); return }
            let data = try JSONSerialization.data(withJSONObject: ["action": "submit_form", "event": ["type": "survey", "name": "Survey"],
                "default": ["do": [["effect": "open_step", "step": target]]]])
            click(controller, try FormDecoding.decode(OnClickModel.self, from: data))
            await pause(0.2)
        }
        for showing in 0..<2 {
            server.reset()
            check(sdk.showBackendContent(root, contents[0], campaign), prefix + "show \(showing)")
            await pause(0.6)
            check(opening()?.session.state.isEmpty == true, prefix + "fresh answers")
            await protect()
            guard opening()?.presentation?.isOpen == true else { await cleanup(root, sdk); return }
            await go(1)
            try await submit(2)
            check(opening()?.content.step == 1, prefix + "invalid submit stays editable")
            opening()?.session.setValue(.string("saved"), for: "answer")
            await go(2)
            await protect()
            await go(1)
            try await submit(99)
            await go(2)
            await protect()
            await go(1)
            rejectedStep = 2
            try await submit(2)
            check(opening()?.content.step == 1, prefix + "rejected destination stays editable")
            opening()?.session.setValue(.string("edited after rejection"), for: "answer")
            rejectedStep = nil
            await go(2)
            await protect()
            await go(1)
            try await submit(2)
            check(await wait { opening()?.content.step == 2 }, prefix + "accepted submit reaches thank you")
            await pause(0.4)
            await go(3)
            await protect()
            await go(4)
            await protect()
            await go(3)
            try await submit(4)
            check(await wait { opening()?.content.step == 4 }, prefix + "second submit reaches thank you")
            await pause(0.4)
            let form = opening()
            if let controller = root.presentedViewController {
                click(controller, OnClickModel(action: .unknown("future"), closeOnClick: false))
                check(form?.presentation?.isOpen == true, prefix + "closeOnClick false stays")
                click(controller, OnClickModel(action: .unknown("future")))
                click(controller, OnClickModel(action: .unknown("future")))
            }
            check(await wait { root.presentedViewController == nil }, prefix + "thank you closes")
            _ = await server.waitFor(2, timeout: 0.2)
            check(closes == showing + 1, prefix + "one normal close")
            check(form?.session.finishReason == .submitted, prefix + "no abandonment")
            check(server.recorded.map(\.path) == ["/close/" + prefix], prefix + "only close tracking: \(server.recorded.map(\.path))")
        }
        for (index, edit) in [false, true].enumerated() {
            server.reset()
            check(sdk.showBackendContent(root, contents[1], campaign), prefix + "show none edit=\(edit)")
            await pause(0.6)
            opening()?.session.setValue(.string("sent"), for: "answer")
            let action = try FormDecoding.decode(OnClickModel.self, from: Data(#"{"action":"submit_form","event":{"type":"survey","name":"Survey"},"default":{"do":[{"effect":"none"}]}}"#.utf8))
            if let controller = root.presentedViewController { click(controller, action) }
            await pause(0.1)
            await protect()
            opening()?.session.setValue(.string(edit ? "unsent" : "sent"), for: "answer")
            await go(2)
            if edit {
                await protect()
                await go(1)
                if let controller = root.presentedViewController { click(controller, action) }
                await pause(0.1)
                await go(2)
            }
            let form = opening()
            if let controller = root.presentedViewController { click(controller, OnClickModel(action: .unknown("future"))) }
            check(await wait { root.presentedViewController == nil }, prefix + "none thank you closes edit=\(edit)")
            check(await wait { closes == index + 3 && form?.session.finishReason == .submitted }, prefix + "none submitted close")
            _ = await server.waitFor(2, timeout: 0.2)
            check(server.recorded.map(\.path) == ["/close/" + prefix], prefix + "none only close tracking")
        }
        check(submissions == 11, prefix + "accepted submits only, no extra submit on unknown taps")
        let submitNone = try FormDecoding.decode(OnClickModel.self, from: Data(#"{"action":"submit_form","event":{"type":"survey","name":"Survey"},"default":{"do":[{"effect":"none"}]}}"#.utf8))
        check(sdk.showBackendContent(root, contents[1], campaign), prefix + "show immediate edit")
        await pause(0.6)
        if let form = opening(), let controller = root.presentedViewController {
            let session = form.session
            session.setValue(.string("sent"), for: "answer")
            await pause(0.1)
            var edited = false
            let observer = session.objectWillChange.sink {
                if !edited, !session.isSubmitting, session.state["submitted"] != nil {
                    session.setValue(.string("unsent"), for: "answer")
                    edited = session.state["answer"] == .string("unsent")
                }
            }
            click(controller, submitNone)
            check(await wait { edited }, prefix + "edit as soon as inputs become editable")
            observer.cancel()
            await go(2)
            await protect()
            check(session.state["answer"] == .string("unsent"), prefix + "immediate edit survives")
        } else { check(false, prefix + "missing immediate edit form") }
        await cleanup(root, sdk)
        for withSubmit in [false, true] {
            server.reset()
            let snack = CampaignContent(contentId: prefix + "snack", templateSystemName: .snackbar1,
                deliveryMethod: .snackBar, contentType: "native", step: 7,
                variables: Variables(frameUI: FrameUI(container: Container()),
                    elements: [Element(type: .text, text: "Saved")] + (withSubmit ? [Element(type: .button, text: "Send", onClick: submitNone)] : [])))
            let throughSnackbar = Campaign(payload: [CampaignVariation(campaignId: "c", experienceId: "e",
                variationId: "v", decisionId: "d", contents: contents + [snack])])
            check(sdk.showBackendContent(root, contents[1], throughSnackbar), prefix + "show snackbar route submit=\(withSubmit)")
            await pause(0.6)
            opening()?.session.setValue(.string("sent"), for: "answer")
            try await submit(7)
            await pause(0.6)
            if let snackbar = root.children.first(where: { $0 is UIHostingController<GravitySnackbarContent> }) {
                click(snackbar, OnClickModel(action: .openStep, step: 2, closeOnClick: true))
                check(await wait { opening()?.content.step == 2 }, prefix + "snackbar reaches input-free window")
                await pause(0.4)
                if let controller = root.presentedViewController { click(controller, OnClickModel(action: .unknown("future"))) }
                check(await wait { root.presentedViewController == nil }, prefix + "unknown closes after snackbar submit=\(withSubmit)")
                _ = await server.waitFor(2, timeout: 0.2)
                check(server.recorded.map(\.path) == ["/close/" + prefix], prefix + "snackbar route only close tracking")
            } else { check(false, prefix + "missing snackbar") }
            await cleanup(root, sdk)
        }
        check(submissions == 14, prefix + "review paths add exactly three accepted submits")
        await cleanup(root, sdk)
    }

    static func run() async {
        guard !started else { return }; started = true
        let previousConfiguration = SdkConfiguration.shared.snapshot
        defer { SdkConfiguration.shared.update { $0 = previousConfiguration } }
        await pause(0.5)
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let root = scene.windows.first(where: \.isKeyWindow)?.rootViewController,
              let server = try? RecordingServer() else { return }
        do { try await server.start() } catch { return }
        defer { server.stop() }
        let mode = ProcessInfo.processInfo.environment["HOSTED_TEST_MODE"] ?? "all"
        if mode == "protected-cover" || mode == "all" {
            for method in methods {
                for result in ["empty", "nil", "valid", "dismissInApp"] {
                    await coveredDismissal(root, server, method: method, result: result)
                }
            }
            await appScreenOverClosingSheet(root, server)
        }
        if mode == "inline-impressions" || mode == "all" {
            do { try await inlineImpressions(root, server) }
            catch { check(false, "Inline impression runner: \(error)") }
        }
        if mode == "inline-root" || mode == "all" {
            do { try await inlineRoot(root, server) }
            catch { check(false, "Inline root runner: \(error)") }
        }
        if mode == "form-unknown" || mode == "all" {
            for method in methods {
                do { try await unknownFormActions(root, server, method: method) }
                catch { check(false, "Unknown form action runner: \(error)") }
            }
        }
        #if CANONICAL_HOSTED
        if mode == "canonical" || mode == "all" {
            do { try await TooltipDecisionPipelineTests().runCanonicalVectors(); cases += 119 }
            catch { check(false, "Canonical runner: \(error)") }
        }
        #endif
        if mode != "protected-cover" && mode != "inline-impressions" && mode != "inline-root" && mode != "form-unknown" && mode != "canonical" && mode != "cancellation" && mode != "impressions" && mode != "single" && mode != "tooltip" {
            for from in methods {
                for to in methods + [.snackBar] {
                    await step(root, server, from: from, to: to, close: true)
                    await step(root, server, from: from, to: to, close: false)
                }
            }
        }
        if mode != "protected-cover" && mode != "inline-impressions" && mode != "inline-root" && mode != "form-unknown" && mode != "canonical" && mode != "impressions" && mode != "single" && mode != "tooltip" {
            for reason in ["user", "invalidation", "background"] { await cancellation(root, server, reason: reason) }
        }
        if mode == "all" || mode == "impressions" {
            for method in methods { await cover(root, server, method: method) }
        }
        if mode == "all" || mode == "single" {
            for open in methods {
                for next in methods + [.snackBar] { await single(root, server, open: open, next: next) }
            }
            for next in methods { await snackbarOpen(root, server, next: next) }
            await emptyVariation(root, server)
        }
        if mode == "all" || mode == "tooltip" {
            await tooltipCover(root, server)
            for method in methods { await tooltipInsideModal(root, server, method: method) }
        }
        log("COMPLETE cases=\(cases) failures=\(failures.count)")
        let result: [String: Any] = ["cases": cases, "failures": failures, "os": UIDevice.current.systemVersion]
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: directory.appendingPathComponent("hosted-results.json"), options: .atomic)
        }
    }
}
