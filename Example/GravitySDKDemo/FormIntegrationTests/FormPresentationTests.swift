import SwiftUI
import UIKit
import XCTest

@testable import GravitySDK
@testable import GravitySDKDemo

final class TooltipDemoRoutingTests: XCTestCase {
    @MainActor func testLocalVisitPreservesSDKIdentityAndRestoresRoute() async throws {
        let previous = "http://127.0.0.1:9"
        TooltipDemoRouting.setProxy(previous)
        GravitySDK.initialize(apiKey: "routing-fixture", section: UUID().uuidString,
            gravityEventCallback: TooltipExampleLog.shared.record, logLevel: .debug)
        GravitySDK.instance.setUser(userId: "existing-user", sessionId: "existing-session")
        let original = GravitySDK.instance
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        let anchor = GravityAnchorView(selector: "anchor_test")
        anchor.frame = CGRect(x: 40, y: 200, width: 200, height: 60)
        root.view.addSubview(anchor)
        let navigation = UINavigationController(rootViewController: root)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<100 {
            if anchor.anchorRegistration != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let registration = try XCTUnwrap(anchor.anchorRegistration)
        registration.ended(silently: false)
        anchor.onReady()
        navigation.pushViewController(UIHostingController(rootView: TooltipLocalDemoView(scenario: "Top edge")), animated: false)
        for _ in 0..<100 {
            if GravitySDK.instance.proxyUrl != previous { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(GravitySDK.instance === original, "Opening a case must preserve the SDK and closed-anchor identity")
        XCTAssertEqual(GravitySDK.instance.user?.custom, "existing-user")
        XCTAssertEqual(GravityLogger.logLevel, .debug)
        XCTAssertTrue(registration.wasUserClosed)
        XCTAssertFalse(registration.isCurrent)
        XCTAssertNotEqual(GravitySDK.instance.proxyUrl, previous)
        navigation.popViewController(animated: false)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(GravitySDK.instance === original)
        XCTAssertEqual(GravitySDK.instance.proxyUrl, previous)
        XCTAssertEqual(GravityLogger.logLevel, .debug)
        XCTAssertTrue(anchor.anchorRegistration === registration)
        XCTAssertTrue(registration.wasUserClosed)
        window.isHidden = true
        window.rootViewController = nil
    }

    func testAllCasesHaveFreshCampaignsPerVisitAndNoQueuedEvents() async throws {
        var previousCampaigns: [String: String] = [:]
        for _ in 0..<2 {
            let server = try TooltipDemoServer()
            let base = try await server.start()
            defer { server.stop() }
            for name in TooltipLocalDemoView.cases {
                let selector = "local-" + name.lowercased().replacingOccurrences(of: " ", with: "-")
                var request = URLRequest(url: URL(string: base + "/choose")!)
                request.httpMethod = "POST"
                request.httpBody = try JSONSerialization.data(withJSONObject: ["data": [["selector": selector]]])
                let (data, _) = try await URLSession.shared.data(for: request)
                let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let rows = try XCTUnwrap(answer["data"] as? [[String: Any]])
                let payload = try XCTUnwrap(rows.first?["payload"] as? [[String: Any]])
                let campaign = try XCTUnwrap(payload.first)
                let id = try XCTUnwrap(campaign["campaignId"] as? String)
                XCTAssertNotEqual(previousCampaigns[selector], id, name)
                previousCampaigns[selector] = id
                let contents = try XCTUnwrap(campaign["contents"] as? [[String: Any]])
                XCTAssertEqual(contents.first?["contentId"] as? String, selector)
                // These examples use engagement URLs, never deferred /event submissions.
                func check(_ value: Any) {
                    if let object = value as? [String: Any] {
                        XCTAssertNil(object["event"], name)
                        if let urls = object["urls"] as? [String] {
                            XCTAssertTrue(urls.allSatisfy { $0.hasPrefix(base + "/tracking/") }, name)
                        }
                        object.values.forEach(check)
                    } else if let values = value as? [Any] { values.forEach(check) }
                }
                check(contents)
            }
        }
    }

    func testFixtureEchoesUserAndKeepsTrackingOnLoopback() async throws {
        let server = try TooltipDemoServer()
        let base = try await server.start()
        defer { server.stop() }
        var request = URLRequest(url: URL(string: base + "/choose")!)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "user": ["uid": "real-user", "ses": "real-session"],
            "data": [["selector": "local-top-edge"]]])
        let (data, _) = try await URLSession.shared.data(for: request)
        let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(answer["user"] as? [String: String], ["uid": "real-user", "ses": "real-session"])
        let rows = try XCTUnwrap(answer["data"] as? [[String: Any]])
        let payload = try XCTUnwrap(rows.first?["payload"] as? [[String: Any]])
        let contents = try XCTUnwrap(payload.first?["contents"] as? [[String: Any]])
        let events = try XCTUnwrap(contents.first?["events"] as? [[String: Any]])
        XCTAssertFalse(events.isEmpty)
        for event in events {
            for url in try XCTUnwrap(event["urls"] as? [String]) {
                XCTAssertTrue(url.hasPrefix(base + "/tracking/"))
            }
        }
    }
}

final class FormPresentationTests: XCTestCase {
    @MainActor private final class Harness {
        let fixture: TemporarySDKFixture
        let sdk: GravitySDK
        let window: UIWindow
        let host = ReadyHost()
        private let log: EventLog
        var events: [TrackingEvent] { log.events }
        var onEvent: ((TrackingEvent) -> Void)? {
            get { log.observer }
            set { log.observer = newValue }
        }
        init(
            preparation: InAppPreparation? = nil, uiSettings: UISettings? = nil,
            fixture: TemporarySDKFixture = TemporarySDKFixture(),
            formEventSchedule: @escaping (@escaping () async -> Void) -> Void = { work in Task { await work() } }
        ) {
            self.fixture = fixture
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
            window = UIWindow(windowScene: scene)
            window.frame = scene.coordinateSpace.bounds
            let log = EventLog()
            self.log = log
            sdk = GravitySDK(
                apiKey: fixture.apiKey, section: fixture.section,
                gravityEventCallback: {
                    log.events.append($0)
                    log.observer?($0)
                },
                productViewBuilder: nil, productFilter: nil, uiSettings: uiSettings, inAppPreparation: preparation,
                visibleImpressionStore: VisibleImpressionStore(
                    fileURL: fixture.root.appendingPathComponent("queue.json")), formEventSchedule: formEventSchedule)
            sdk.proxyUrl = "http://127.0.0.1:9"
            fixture.initialize(sdk)
            window.rootViewController = host
            window.makeKeyAndVisible()
        }
        func dispose() {
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        var opening: FormOpening? { (host.presentedViewController as? FormHostProviding)?.formOpening }
    }
    @MainActor private final class ReadyHost: UIViewController {
        var appeared = false
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            appeared = true
        }
    }
    private final class EventLog {
        var events: [TrackingEvent] = []
        var observer: ((TrackingEvent) -> Void)?
    }
    private func action(_ effects: String = #"{"effect":"none"}"#) throws -> FormAction {
        try FormDecoding.decode(
            FormAction.self,
            from: Data(
                """
                {"event":{"type":"feedback","name":"Survey"},"default":{"do":[\(effects)]}}
                """.utf8))
    }
    private func content(_ id: String = "root", step: Int = 0, method: String = "modal", forms: Bool = true) throws
        -> CampaignContent
    {
        try FormDecoding.decode(
            CampaignContent.self,
            from: Data(
                """
                {"contentId":"\(id)","contentType":"native","deliveryMethod":"\(method)","step":\(step),
                 "variables":{"frameUI":{"container":{"style":{"padding":{"top":30,"bottom":20,"left":20,"right":20}}}},
                 "elements":[\(forms ? #"{"type":"text-input","attributeName":"text","placeholder":"Feedback","required":true,"maxLength":4},"# : "")
                  {"type":"text","text":"body"}]}}
                """.utf8))
    }
    private func campaign(_ contents: [CampaignContent]) -> Campaign {
        Campaign(payload: [
            CampaignVariation(
                campaignId: "original-campaign", experienceId: "original-experience",
                variationId: "variation", decisionId: "decision", contents: contents)
        ])
    }
    @MainActor private func until(_ description: String, _ condition: @escaping () -> Bool) async {
        let check = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        check.expectationDescription = description
        await fulfillment(of: [check], timeout: 5)
    }
    @MainActor private func present(
        _ h: Harness, _ content: CampaignContent, campaign: Campaign? = nil,
        binding: CampaignContent? = nil
    ) async throws -> FormOpening {
        await h.sdk.offlineEventQueue.stop()
        await until("host appeared") { h.host.appeared }
        XCTAssertTrue(
            h.sdk.showBackendContent(
                h.host, content, campaign ?? self.campaign([content]),
                pageContext: PageContext(type: .other, data: [], location: "/original"), bindingContent: binding))
        await until("appeared form") { h.opening?.appeared == true }
        return try XCTUnwrap(h.opening)
    }
    @MainActor private func close(_ h: Harness, _ id: String = "root") async {
        let done = expectation(description: "physical dismissal")
        h.sdk.dismissInApp(contentId: id) {
            XCTAssertTrue($0)
            done.fulfill()
        }
        await fulfillment(of: [done], timeout: 5)
    }
    @MainActor func testDetachedHostKeepsSourceBeforeAndAfterPreparation() async throws {
        try await checkDetachedHost(method: "modal", duringPreparation: false)
        try await checkDetachedHost(method: "bottom-sheet", duringPreparation: false)
        try await checkDetachedHost(method: "full-screen", duringPreparation: false)
        try await checkDetachedHost(method: "modal", duringPreparation: true)
        try await checkDetachedHost(method: "bottom-sheet", duringPreparation: true)
        try await checkDetachedHost(method: "full-screen", duringPreparation: true)
    }
    @MainActor private func checkDetachedHost(method: String, duringPreparation: Bool) async throws {
        let navigation = UINavigationController()
        let preparation = InAppPreparation { content, _ in
            if duringPreparation {
                let popped = await MainActor.run { navigation.popViewController(animated: false) }
                await self.until("preparation detached host") { popped?.viewIfLoaded?.window == nil }
            }
            return content
        }
        let h = Harness(preparation: preparation)
        defer { h.dispose() }
        h.window.rootViewController = nil
        navigation.setViewControllers([UIViewController(), h.host], animated: false)
        h.window.rootViewController = navigation
        let root = try content(method: method)
        let target = try content("target", step: 2)
        let opening = try await present(h, root, campaign: campaign([root, target]))
        opening.session.setValue(.string("raw"), for: "text")
        if !duringPreparation {
            navigation.popViewController(animated: false)
            await until("host detached from window") { h.host.viewIfLoaded?.window == nil }
        }
        XCTAssertNotNil(opening.controller?.viewIfLoaded?.window)
        await h.sdk.submitForm(try action(#"{"effect":"open_step","step":2}"#), opening: opening)
        XCTAssertNotNil(opening.controller?.presentingViewController)
        XCTAssertNotNil(opening.controller?.viewIfLoaded?.window)
        XCTAssertFalse(opening.session.isFinished)
        XCTAssertEqual(opening.session.state["text"], .string("raw"))
        XCTAssertTrue(opening.session.canSubmit(root.variables?.elements ?? []))
        XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 0)
        await close(h)
    }
    @MainActor func testFullScreenHostOutsideVisibleContainerPathKeepsSource() async throws {
        for tab in [true, false] {
            for duringPreparation in [false, true] {
                try await checkFullScreenContainerHost(tab: tab, duringPreparation: duringPreparation, moveOffPath: true)
            }
        }
    }
    @MainActor func testFullScreenHostOnVisibleContainerPathCanReplaceSource() async throws {
        for tab in [true, false] {
            try await checkFullScreenContainerHost(tab: tab, duringPreparation: false, moveOffPath: false)
        }
    }
    @MainActor private func checkFullScreenContainerHost(
        tab: Bool, duringPreparation: Bool, moveOffPath: Bool
    ) async throws {
        let tabs = UITabBarController()
        let navigation = UINavigationController()
        let other = UIViewController()
        func changeVisibleChild() {
            if tab { tabs.selectedIndex = 1 }
            else { navigation.pushViewController(other, animated: false) }
        }
        let preparation = InAppPreparation { content, _ in
            if moveOffPath && duringPreparation {
                await MainActor.run { changeVisibleChild() }
            }
            return content
        }
        let h = Harness(preparation: preparation)
        defer { h.dispose() }
        h.window.rootViewController = nil
        if tab {
            tabs.setViewControllers([h.host, other], animated: false)
            h.window.rootViewController = tabs
        } else {
            navigation.setViewControllers([h.host], animated: false)
            h.window.rootViewController = navigation
        }
        let root = try content(method: "full-screen")
        let target = try content("target", step: 2)
        let opening = try await present(h, root, campaign: campaign([root, target]))
        let controller = try XCTUnwrap(opening.controller)
        opening.session.setValue(.string("raw"), for: "text")
        if moveOffPath && !duringPreparation { changeVisibleChild() }
        await h.sdk.submitForm(try action(#"{"effect":"open_step","step":2}"#), opening: opening)
        XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 0)
        if moveOffPath {
            XCTAssertTrue(tab ? tabs.selectedViewController === other : navigation.topViewController === other)
            XCTAssertNotNil(controller.presentingViewController)
            XCTAssertNotNil(controller.viewIfLoaded?.window)
            XCTAssertFalse(opening.session.isFinished)
            XCTAssertTrue(opening.session.canSubmit(root.variables?.elements ?? []))
            XCTAssertEqual(opening.session.state["text"], .string("raw"))
            await close(h)
        } else {
            let destination = try XCTUnwrap(h.opening)
            XCTAssertEqual(destination.content.contentId, "target")
            XCTAssertTrue(destination.session === opening.session)
            XCTAssertEqual(destination.session.state["text"], .string("raw"))
            await close(h, "target")
        }
        XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 1)
    }
    @MainActor func testDismissUnderHostCoverRejectsWithoutChangingEitherScreen() async throws {
        for method in ["modal", "bottom-sheet", "full-screen"] {
            let h = Harness()
            defer { h.dispose() }
            let opening = try await present(h, content(method: method))
            opening.session.setValue(.string("raw"), for: "text")
            let controller = try XCTUnwrap(opening.controller)
            let cover = UIViewController()
            cover.modalPresentationStyle = .fullScreen
            let shown = expectation(description: "covered")
            controller.present(cover, animated: false) { shown.fulfill() }
            await fulfillment(of: [shown], timeout: 5)
            let rejected = expectation(description: "covered dismissal rejected")
            h.sdk.dismissInApp(contentId: "root") { XCTAssertFalse($0); rejected.fulfill() }
            await fulfillment(of: [rejected], timeout: 5)
            XCTAssertTrue(h.host.presentedViewController === controller)
            XCTAssertTrue(controller.presentedViewController === cover)
            XCTAssertFalse(opening.session.isFinished)
            XCTAssertTrue(opening.presentation?.isOpen == true)
            XCTAssertEqual(opening.session.state["text"], .string("raw"))
            XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 0)
            let uncovered = expectation(description: "uncovered")
            cover.dismiss(animated: false) { uncovered.fulfill() }
            await fulfillment(of: [uncovered], timeout: 5)
            await close(h)
            XCTAssertNil(h.host.presentedViewController)
            XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 1)
        }
    }
    @MainActor func testIdentityInvalidationUnderCoverRemovesFormOnlyAfterUncovering() async throws {
        for method in ["modal", "bottom-sheet", "full-screen"] {
            for style in [UIModalPresentationStyle.fullScreen, .overFullScreen] {
                let h = Harness()
                defer { h.dispose() }
                let opening = try await present(h, content(method: method))
                let controller = try XCTUnwrap(opening.controller)
                let cover = UIViewController()
                cover.modalPresentationStyle = style
                let shown = expectation(description: "covered identity")
                controller.present(cover, animated: false) { shown.fulfill() }
                await fulfillment(of: [shown], timeout: 5)
                h.sdk.setUser(userId: "replacement", sessionId: "session")
                XCTAssertEqual(opening.session.finishReason, .invalidated)
                XCTAssertTrue(h.host.presentedViewController === controller)
                XCTAssertTrue(controller.presentedViewController === cover)
                XCTAssertTrue(controller.view.isHidden)
                let uncovered = expectation(description: "identity uncovered")
                cover.dismiss(animated: false) { uncovered.fulfill() }
                await fulfillment(of: [uncovered], timeout: 5)
                await until("invalid form eventually removed") { h.host.presentedViewController == nil }
                XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 0)
            }
        }
    }
    @MainActor func testSubmitIdentityIsCapturedAtAcceptanceNotOpeningOrTaskStart() async throws {
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        var work: (() async -> Void)?
        let h = Harness(formEventSchedule: { work = $0 })
        defer { h.dispose() }
        h.sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        try await h.sdk.resetUser()
        let sessions = GravityRepository.instance.sessionManager
        func adopt(_ uid: String, _ ses: String) async throws {
            let request = try await sessions.beginRequest(customUser: nil, generation: sessions.generation)
            try sessions.accept(User(uid: uid, ses: ses), for: request)
            sessions.finish(request)
        }
        try await adopt("opening-uid", "opening-ses")
        let opening = try await present(h, content())
        try await adopt("accepted-uid", "accepted-ses")
        XCTAssertFalse(opening.session.isFinished)
        opening.session.setValue(.string("raw"), for: "text")
        await h.sdk.submitForm(try action(), opening: opening)
        XCTAssertTrue(server.recorded.isEmpty)
        try await adopt("later-uid", "later-ses")
        await (try XCTUnwrap(work))()
        let event = try XCTUnwrap(server.recorded.first { $0.path == "/event" })
        let user = try XCTUnwrap(event.body["user"] as? [String: Any])
        XCTAssertEqual(user["uid"] as? String, "accepted-uid")
        XCTAssertEqual(user["ses"] as? String, "accepted-ses")
        await close(h)
    }
    @MainActor func testHostFullScreenCoverPreservesEveryFormHost() async throws {
        for method in ["modal", "bottom-sheet", "full-screen"] {
            let h = Harness()
            defer { h.dispose() }
            let opening = try await present(h, content(method: method))
            opening.session.setValue(.string("raw"), for: "text")
            let controller = try XCTUnwrap(opening.controller)
            let cover = UIViewController()
            cover.modalPresentationStyle = .fullScreen
            let shown = expectation(description: "host cover appeared")
            controller.present(cover, animated: false) { shown.fulfill() }
            await fulfillment(of: [shown], timeout: 5)
            XCTAssertFalse(opening.session.isFinished, method)
            XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 0, method)
            let removed = expectation(description: "host cover removed")
            cover.dismiss(animated: false) { removed.fulfill() }
            await fulfillment(of: [removed], timeout: 5)
            XCTAssertTrue(h.opening === opening)
            XCTAssertEqual(opening.session.state["text"], .string("raw"))
            XCTAssertTrue(opening.session.canSubmit(opening.content.variables?.elements ?? []))
            await close(h)
        }
    }
    @MainActor func testUnshowableSnackbarStepKeepsSourceBeforeAndAfterPreparation() async throws {
        for invalid in ["template", "frame", "prepared-template", "prepared-frame", "prepared-null"] {
            let root = try content()
            let bad = CampaignContent(
                contentId: "target", templateSystemName: invalid.contains("template") ? .unknown : .snackbar1,
                deliveryMethod: .snackBar, contentType: "native", step: 2,
                variables: invalid.contains("frame") ? nil : Variables(frameUI: FrameUI(container: Container())))
            let valid = CampaignContent(
                contentId: "target", templateSystemName: .snackbar1,
                deliveryMethod: .snackBar, contentType: "native", step: 2,
                variables: Variables(
                    frameUI: FrameUI(container: Container()), elements: [Element(type: .text, text: "target")]))
            let prepared = invalid.hasPrefix("prepared")
            let h = Harness(preparation: prepared ? InAppPreparation { _, _ in invalid == "prepared-null" ? nil : bad } : nil)
            defer { h.dispose() }
            let opening = try await present(h, root, campaign: campaign([root, prepared ? valid : bad]))
            opening.session.setValue(.string("raw"), for: "text")
            await h.sdk.submitForm(try action(#"{"effect":"open_step","step":2}"#), opening: opening)
            XCTAssertTrue(h.opening === opening, invalid)
            XCTAssertFalse(opening.session.isFinished, invalid)
            XCTAssertFalse(opening.session.isTransferring(owner: opening.id))
            XCTAssertEqual(opening.session.state["text"], .string("raw"))
            XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 0)
            if h.host.presentedViewController != nil { await close(h) }
        }
    }
    @MainActor func testUnsupportedSubmitDestinationsKeepEverySourceAndEmitOneEvent() async throws {
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        server.setResponseHandler { _ in .init(json: [:]) }
        for method in ["modal", "bottom-sheet", "full-screen"] {
            for destination in ["inline", "json", "unknown"] {
                for prepared in [false, true] {
                    let source = try content(method: method)
                    let invalid = try content("target", step: 2, method: destination)
                    let valid = try content("target", step: 2)
                    let h = Harness(preparation: prepared ? InAppPreparation { _, _ in invalid } : nil)
                    defer { h.dispose() }
                    h.sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
                    let before = server.recorded.filter { $0.path == "/event" }.count
                    let opening = try await present(h, source, campaign: campaign([source, prepared ? valid : invalid]))
                    opening.session.setValue(.string("raw"), for: "text")
                    await h.sdk.submitForm(try action(#"{"effect":"open_step","step":2}"#), opening: opening)
                    XCTAssertTrue(h.opening === opening, "\(method)/\(destination)/\(prepared)")
                    XCTAssertFalse(opening.session.isFinished)
                    XCTAssertFalse(opening.session.isTransferring(owner: opening.id))
                    XCTAssertEqual(opening.session.state["text"], .string("raw"))
                    await until("one accepted submit event") { server.recorded.filter { $0.path == "/event" }.count == before + 1 }
                    XCTAssertEqual(server.recorded.filter { $0.path == "/event" }.count, before + 1)
                    XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 0)
                    await close(h)
                }
            }
        }
    }
    @MainActor func testTallNonFormModalKeepsScreenHeightCap() async throws {
        let h = Harness()
        defer { h.dispose() }
        let rows = (0..<50).map { Element(type: .text, text: "A tall non-form modal row \($0)") }
        let root = CampaignContent(
            contentId: "root", deliveryMethod: .modal, contentType: "native", step: 0,
            variables: Variables(frameUI: FrameUI(container: Container()), elements: rows))
        let opening = try await present(h, root)
        func probes(_ view: UIView) -> [ModalFrameProbe.FrameView] {
            (view as? ModalFrameProbe.FrameView).map { [$0] } ?? view.subviews.flatMap(probes)
        }
        let controller = try XCTUnwrap(opening.controller)
        await until("non-form modal measured") { probes(controller.view).first?.bounds.height ?? 0 > 500 }
        XCTAssertEqual(
            try XCTUnwrap(probes(controller.view).first).bounds.height, UIScreen.main.bounds.height * 0.8, accuracy: 1)
        await close(h)
    }
    @MainActor func testAcceptedSubmissionKeepsQueueCredentialsAndUsesCurrentRouteBeforeTaskStarts() async throws {
        let oldServer = try RecordingServer()
        let newServer = try RecordingServer()
        try await oldServer.start()
        try await newServer.start()
        defer {
            oldServer.stop()
            newServer.stop()
        }
        newServer.setResponseHandler { _ in .init(json: [:], status: 503) }
        var work: (() async -> Void)?
        let oldFixture = TemporarySDKFixture(apiKey: "old-key", section: "old-section")
        let h = Harness(fixture: oldFixture, formEventSchedule: { work = $0 })
        defer { h.dispose() }
        h.sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: oldServer.url)
        h.sdk.setUser(userId: "original", sessionId: "original-session")
        let opening = try await present(h, content())
        opening.session.setValue(.string("raw"), for: "text")
        await h.sdk.submitForm(try action(), opening: opening)
        XCTAssertNotNil(work)
        XCTAssertTrue(oldServer.recorded.isEmpty)
        // The route is process-level and resolved at send time; the queue and key stay owned by the accepting SDK.
        h.sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: newServer.url)
        let replacementFixture = TemporarySDKFixture(apiKey: "new-key", section: "new-section")
        let replacement = replacementFixture.initialize()
        replacement.setOptions(options: nil, contentSettings: nil, proxyUrl: newServer.url)
        await replacement.offlineEventQueue.stop()
        replacement.setUser(userId: "replacement", sessionId: "replacement-session")
        let send = try XCTUnwrap(work)
        await send()
        let sent = try XCTUnwrap(newServer.recorded.first { $0.path == "/event" })
        XCTAssertEqual(sent.body["sec"] as? String, "old-section")
        XCTAssertEqual((sent.body["user"] as? [String: Any])?["custom"] as? String, "original")
        XCTAssertEqual(sent.headers.first { $0.key.lowercased() == "authorization" }?.value, "Bearer old-key")
        XCTAssertTrue(oldServer.recorded.isEmpty)
        let oldPending = await h.sdk.pendingDeliveries()
        let newPending = await replacement.pendingDeliveries()
        XCTAssertEqual(oldPending, 1)
        XCTAssertEqual(newPending, 0)
    }
    @MainActor func testAcceptedFormKeepsIdentityAndOptionsAcrossResetBeforeTaskStarts() async throws {
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        var work: (() async -> Void)?
        let h = Harness(formEventSchedule: { work = $0 })
        defer { h.dispose() }
        h.sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        try await h.sdk.restoreUserId("before-submit")
        let sessions = GravityRepository.instance.sessionManager
        let before = try await sessions.beginRequest(customUser: nil, generation: sessions.generation)
        try sessions.accept(User(uid: "before-submit", ses: "before-submit-session"), for: before)
        sessions.finish(before)
        let opening = try await present(h, content())
        opening.session.setValue(.string("raw"), for: "text")
        await h.sdk.submitForm(try action(), opening: opening)
        try await h.sdk.resetUser()
        let initializer = try await sessions.beginRequest(customUser: nil, generation: sessions.generation)
        try sessions.accept(User(uid: "at-send", ses: "at-send-session"), for: initializer)
        sessions.finish(initializer)
        h.sdk.setOptions(options: Options(isReturnCounter: true), contentSettings: nil, proxyUrl: server.url)
        let send = try XCTUnwrap(work)
        await send()
        let event = try XCTUnwrap(server.recorded.first { $0.path == "/event" })
        XCTAssertEqual(event.body["user"] as? [String: String], ["uid": "before-submit", "ses": "before-submit-session"])
        XCTAssertEqual((event.body["options"] as? [String: Any])?["isReturnCounter"] as? Bool, false)
        XCTAssertEqual(server.recorded.filter { $0.path == "/event" }.count, 1)
        XCTAssertEqual(sessions.snapshot(customUser: nil).user.uid, "at-send")
        XCTAssertEqual(sessions.snapshot(customUser: nil).user.ses, "at-send-session")
    }
    @MainActor func testAcceptedFormKeepsCustomUserAcrossSetUserBeforeTaskStarts() async throws {
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        var work: (() async -> Void)?
        let h = Harness(formEventSchedule: { work = $0 })
        defer { h.dispose() }
        h.sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        h.sdk.setUser(userId: "accepted-custom", sessionId: "accepted-session")
        let opening = try await present(h, content())
        opening.session.setValue(.string("raw"), for: "text")
        await h.sdk.submitForm(try action(), opening: opening)
        h.sdk.setUser(userId: "later-custom", sessionId: "later-session")
        let send = try XCTUnwrap(work)
        await send()
        let event = try XCTUnwrap(server.recorded.first { $0.path == "/event" })
        XCTAssertEqual(event.body["user"] as? [String: String], ["custom": "accepted-custom", "ses": "accepted-session"])
        XCTAssertEqual(h.sdk.user?.custom, "later-custom")
    }
    @MainActor func testPreparedContentIdRetainsVisibleCampaignFenceAfterClose() async throws {
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        for forms in [false, true] {
            let prepared = try content("prepared", forms: forms)
            let h = Harness(preparation: InAppPreparation { _, _ in prepared })
            defer { h.dispose() }
            server.reset(campaigns: [["campaignId": "campaign", "priority": 1]], content: [["payload": [[
                "campaignId": "campaign", "experienceId": "experience", "variationId": "variation", "decisionId": "decision",
                "contents": [["contentId": "original", "deliveryMethod": "modal", "contentType": "native", "step": 0,
                              "variables": ["elements": [["type": "text", "text": "Original content"]]]]]
            ]]]])
            h.sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            await until("prepared host ready") { h.host.appeared }
            let page = PageContext(type: .other, data: [], location: "/prepared")
            let request = try XCTUnwrap(h.sdk.trackViewTask(pageContext: page, viewController: h.host))
            await request.value
            await until("prepared content visibly rendered") { h.opening?.impression?.hasFired == true }
            XCTAssertEqual(h.opening?.content.contentId, "prepared")
            await close(h, "prepared")
            let next = h.sdk.presentationGate.beginRequest(location: page.location, newScreen: false)
            let reservation = h.sdk.presentationGate.reserve(campaignId: "campaign", request: next)
            XCTAssertNil(reservation, "Prepared content must mark the campaign visible even without a WRIMP URL, forms=\(forms)")
            if let reservation { h.sdk.presentationGate.cancel(reservation) }
        }
    }
    @MainActor func testRegisteredFormRemovedBeforeAppearanceDoesNotReportClose() async throws {
        let h = Harness()
        defer { h.dispose() }
        let root = try content()
        let opening = FormOpening(
            session: FormSession(hasFormElements: true), content: root, binding: root, campaign: campaign([root]))
        XCTAssertFalse(opening.appeared)
        let noClose = expectation(description: "no pre-appearance close callback")
        noClose.isInverted = true
        h.onEvent = { if $0 is ContentCloseEvent { noClose.fulfill() } }
        let presentation = h.sdk.registerInApp(
            root, opening.campaign, formOpening: opening, performDismiss: { $0(true) })
        opening.presentation = presentation
        await close(h)
        await fulfillment(of: [noClose], timeout: 0.2)
        XCTAssertEqual(opening.session.finishReason, .dismiss)
        XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 0)
        withExtendedLifetime(presentation) {}
    }
    @MainActor func testFormEffectCoverProtectsUnconfirmedOpeningUntilDestinationFrame() async throws {
        for pair in [("modal", "bottom-sheet"), ("bottom-sheet", "full-screen"), ("full-screen", "modal")] {
            let h = Harness()
            defer { h.dispose() }
            await until("host appeared") { h.host.appeared }
            await h.sdk.offlineEventQueue.stop()
            var releases = 0
            var confirmations = 0
            let source = try content(method: pair.0)
            let target = try content("target", step: 2, method: pair.1)
            let request = h.sdk.presentationGate.beginRequest(location: "/transfer", newScreen: true)
            let reservation = try XCTUnwrap(
                h.sdk.presentationGate.reserve(campaignId: "original-campaign", request: request))
            let impression = ModalImpressionSession(
                confirm: {
                    confirmations += 1
                    return false
                },
                release: {
                    releases += 1
                    h.sdk.presentationGate.closed(contentId: source.contentId)
                })
            h.window.alpha = 0
            XCTAssertTrue(
                h.sdk.presentationGate.present(reservation, contentIds: [source.contentId, target.contentId]) {
                    h.sdk.showBackendContent(h.host, source, campaign([source, target]), impressionSession: impression)
                })
            await until("source attached without visible frame") { h.opening?.appeared == true }
            let opening = try XCTUnwrap(h.opening)
            var coveredAtRemoval = false
            let originalDismiss = opening.onExternalDismiss
            opening.onExternalDismiss = {
                coveredAtRemoval = h.window.subviews.contains {
                    $0.accessibilityIdentifier == "gravity.form.transition"
                }
                originalDismiss?()
            }
            opening.session.setValue(.string("raw"), for: "text")
            await h.sdk.submitForm(try action(#"{"effect":"open_step","step":2}"#), opening: opening)
            XCTAssertTrue(coveredAtRemoval, "source removal must retain its committed visual frame")
            let destination = try XCTUnwrap(h.opening)
            XCTAssertEqual(destination.content.contentId, "target")
            XCTAssertFalse(
                destination.controller?.transitionCoordinator?.isAnimated ?? false,
                "replacement must not animate in again")
            await until("destination cover retired") {
                !h.window.subviews.contains { $0.accessibilityIdentifier == "gravity.form.transition" }
            }
            XCTAssertEqual(releases, 0, "unconfirmed WRIMP scope must never release during replacement")
            XCTAssertNil(
                h.sdk.presentationGate.reserve(campaignId: "original-campaign", request: request),
                "destination still owns its campaign scope")
            XCTAssertEqual(confirmations, 0, "silent source replacement must not manufacture a visible frame")
            XCTAssertFalse(impression.hasFired)
            // Finish while still physically invisible: explicitClose must also stay frame-gated.
            await close(h, "target")
            XCTAssertEqual(confirmations, 0)
        }
    }
    @MainActor func testShowableSnackbarReplacementRevealsDestinationWithoutSourceClose() async throws {
        let h = Harness()
        defer { h.dispose() }
        let root = try content()
        let target = CampaignContent(
            contentId: "target", templateSystemName: .snackbar1, deliveryMethod: .snackBar,
            contentType: "native", step: 2,
            variables: Variables(
                frameUI: FrameUI(container: Container()), elements: [Element(type: .text, text: "Snackbar destination")]
            ))
        let opening = try await present(h, root, campaign: campaign([root, target]))
        var coveredAtRemoval = false
        let originalDismiss = opening.onExternalDismiss
        opening.onExternalDismiss = {
            coveredAtRemoval = h.window.subviews.contains { $0.accessibilityIdentifier == "gravity.form.transition" }
            originalDismiss?()
        }
        opening.session.setValue(.string("raw"), for: "text")
        await h.sdk.submitForm(try action(#"{"effect":"open_step","step":2}"#), opening: opening)
        await until("snackbar attached and uncovered") {
            !h.host.children.isEmpty
                && !h.window.subviews.contains { $0.accessibilityIdentifier == "gravity.form.transition" }
        }
        XCTAssertTrue(coveredAtRemoval)
        XCTAssertNil(h.host.presentedViewController)
        XCTAssertFalse(opening.session.isFinished)
        XCTAssertNotEqual(opening.session.currentOwner, opening.id)
        XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 0)
        await close(h, "target")
        XCTAssertEqual(opening.session.finishReason, .dismiss)
    }
    @MainActor func testNoneUsesFrozenVisibleSnapshotAndCanBeSubmittedAgain() async throws {
        let h = Harness()
        defer { h.dispose() }
        let opening = try await present(h, content())
        let parsed = try action()
        await h.sdk.submitForm(parsed, opening: opening)
        XCTAssertNil(opening.session.state["submitted"], "invalid recheck has no side effects")
        opening.session.setValue(.string(" raw"), for: "text")
        await h.sdk.submitForm(parsed, opening: opening)
        XCTAssertEqual(opening.session.state["submitted"], .string("true"))
        XCTAssertFalse(opening.session.isSubmitting)
        XCTAssertFalse(opening.session.isFinished)
        XCTAssertEqual(opening.session.pageContext.location, "/original")
        await h.sdk.submitForm(parsed, opening: opening)
        XCTAssertFalse(opening.session.isFinished)
        await close(h)
        XCTAssertEqual(opening.session.finishReason, .dismiss)
        XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 1, "close callback does not require onClose")
    }
    @MainActor func testTerminalEffectsCommitDismissalBeforeNavigationAndStopLaterEffects() async throws {
        for effect in [
            #"{"effect":"close"}"#, #"{"effect":"open_url","url":"https://example.invalid","type":"webview"}"#,
            #"{"effect":"open_deeplink","deeplink":"example://form"}"#,
        ] {
            let h = Harness()
            defer { h.dispose() }
            let opening = try await present(h, content())
            opening.session.setValue(.string("raw"), for: "text")
            await h.sdk.submitForm(
                try action(effect + #",{"effect":"open_url","url":"https://never.invalid"}"#), opening: opening)
            XCTAssertNil(h.host.presentedViewController)
            XCTAssertEqual(opening.session.finishReason, .submitted)
            XCTAssertFalse(opening.session.isSubmitting)
            XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 1)
            await until("terminal close callback") { h.events.contains { $0 is ContentCloseEvent } }
            let closeIndex = try XCTUnwrap(h.events.firstIndex { $0 is ContentCloseEvent })
            if effect.contains("open_") {
                await until("terminal navigation callback") {
                    h.events.contains { $0 is FollowUrlEvent || $0 is FollowDeeplinkEvent }
                }
                let nav = try XCTUnwrap(h.events.firstIndex { $0 is FollowUrlEvent || $0 is FollowDeeplinkEvent })
                XCTAssertLessThan(closeIndex, nav)
            }
            let count = h.events.count
            await h.sdk.submitForm(try action(), opening: opening)
            XCTAssertEqual(h.events.count, count)
        }
    }
    @MainActor func testIdentityChangesSilentlyInvalidateOnlyActualFormsIncludingPreparedReplacement() async throws {
        for change in ["set", "reset", "restore", "replace"] {
            let h = Harness()
            defer { h.dispose() }
            let source = try content("slot", forms: false)
            let replacement = try content("prepared")
            let opening = try await present(h, replacement, campaign: campaign([source]), binding: source)
            XCTAssertTrue(opening.session.hasFormElements)
            XCTAssertEqual(opening.variation?.campaignId, "original-campaign")
            opening.session.setValue(.string("raw"), for: "text")
            switch change {
            case "set": h.sdk.setUser(userId: "new", sessionId: "session")
            case "reset": try await h.sdk.resetUser()
            case "restore": try await h.sdk.restoreUserId("restored")
            default: _ = TemporarySDKFixture().initialize()
            }
            XCTAssertTrue(opening.session.isFinished)
            await until("invalidated form physically removed") { h.host.presentedViewController == nil }
            await h.sdk.submitForm(try action(), opening: opening)
            XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent || $0 is FollowUrlEvent }.count, 0, change)
            XCTAssertNil(opening.session.state["submitted"])
        }
        let h = Harness()
        defer { h.dispose() }
        let opening = try await present(h, content(forms: false))
        XCTAssertFalse(opening.session.hasFormElements)
        h.sdk.setUser(userId: "new", sessionId: "session")
        XCTAssertNotNil(h.host.presentedViewController)
        await close(h)
    }
    @MainActor func testSameUserAssignmentPreservesFormAndExternalRemovalFinishesOnce() async throws {
        let h = Harness()
        defer { h.dispose() }
        h.sdk.setUser(userId: "same", sessionId: "session")
        let opening = try await present(h, content())
        opening.session.setValue(.string("raw"), for: "text")
        h.sdk.setUser(userId: "same", sessionId: "session")
        XCTAssertFalse(opening.session.isFinished)
        let removed = expectation(description: "UIKit external dismissal")
        h.host.dismiss(animated: false) { removed.fulfill() }
        await fulfillment(of: [removed], timeout: 5)
        await until("external ownership finished") { opening.session.isFinished }
        XCTAssertEqual(opening.session.finishReason, .dismiss)
        XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 1)
        opening.onExternalDismiss?()
        XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 1)
    }
    @MainActor func testPreparedFormStepSharesSessionIgnoresLockAndDoesNotCloseSource() async throws {
        let reached = expectation(description: "preparation started")
        var resume: CheckedContinuation<CampaignContent?, Never>?
        let h = Harness(
            preparation: InAppPreparation { content, _ in
                reached.fulfill()
                return await withCheckedContinuation { resume = $0 }
            })
        defer { h.dispose() }
        let source = try content()
        let target = try content("target", step: 2)
        let opening = try await present(h, source, campaign: campaign([source, target]))
        opening.session.setValue(.string("raw"), for: "text")
        let submit = Task {
            await h.sdk.submitForm(try self.action(#"{"effect":"open_step","step":2}"#), opening: opening)
        }
        await fulfillment(of: [reached], timeout: 5)
        XCTAssertTrue(opening.session.isSubmitting)
        opening.session.setValue(.string("bad"), for: "text")
        XCTAssertEqual(opening.session.state["text"], .string("raw"))
        h.sdk.lockPresentation()
        resume?.resume(returning: target)
        try await submit.value
        let destination = try XCTUnwrap(h.opening)
        XCTAssertTrue(destination.session === opening.session)
        XCTAssertEqual(destination.session.state["text"], .string("raw"))
        XCTAssertNotEqual(destination.id, opening.id)
        XCTAssertFalse(destination.session.isFinished)
        XCTAssertFalse(destination.session.isSubmitting)
        XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 0)
        await close(h, "target")
        XCTAssertEqual(destination.session.finishReason, .dismiss)
        XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 1)
    }
    @MainActor func testFailedAndStalePreparationKeepsOrRemovesSourceAsSpecified() async throws {
        for outcome in ["nil", "mismatch", "dismiss", "identity"] {
            let reached = expectation(description: "preparation started \(outcome)")
            var resume: CheckedContinuation<CampaignContent?, Never>?
            let h = Harness(
                preparation: InAppPreparation { _, _ in
                    reached.fulfill()
                    return await withCheckedContinuation { resume = $0 }
                })
            defer { h.dispose() }
            let source = try content()
            let target = try content("target", step: 2)
            let opening = try await present(h, source, campaign: campaign([source, target]))
            opening.session.setValue(.string("raw"), for: "text")
            let submit = Task {
                await h.sdk.submitForm(try self.action(#"{"effect":"open_step","step":2}"#), opening: opening)
            }
            await fulfillment(of: [reached], timeout: 5)
            if outcome == "dismiss" { await close(h) }
            if outcome == "identity" { h.sdk.setUser(userId: "new", sessionId: "new") }
            resume?.resume(
                returning: outcome == "nil"
                    ? nil : outcome == "mismatch" ? try content("target", step: 2, method: "full-screen") : target)
            try await submit.value
            XCTAssertFalse(opening.session.isSubmitting)
            if outcome == "nil" || outcome == "mismatch" {
                XCTAssertTrue(h.opening === opening)
                XCTAssertFalse(opening.session.isFinished)
                XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 0)
                await close(h)
            } else {
                await until("stale target not attached") { h.host.presentedViewController == nil }
                XCTAssertTrue(opening.session.isFinished)
                XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, outcome == "dismiss" ? 1 : 0)
            }
        }
    }
    private func lifecycleVectors(_ ids: Set<String>) throws -> [[String: Any]] {
        let url = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "presentation-lifecycle", withExtension: "json"))
        let file = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let vectors = (file["vectors"] as! [[String: Any]]).filter { ids.contains($0["id"] as! String) }
        XCTAssertEqual(vectors.count, ids.count)
        return vectors
    }
    @MainActor func testSharedLifecycleIdentityVectors() async throws {
        for vector in try lifecycleVectors(Set((1...7).map { String(format: "LIFE-%03d", $0) })) {
            let id = vector["id"] as! String
            let input = vector["input"] as! [String: Any]
            let actions = input["actions"] as! [String]
            let expected = vector["expectedOutcome"] as! [String: Any]
            let pending = input["state"] as? String == "step_preparation_pending"
            let reached = pending ? expectation(description: id + " preparation") : nil
            var resume: CheckedContinuation<CampaignContent?, Never>?
            let h = Harness(
                preparation: pending
                    ? InAppPreparation { _, _ in
                        reached?.fulfill()
                        return await withCheckedContinuation { resume = $0 }
                    } : nil)
            defer { h.dispose() }
            h.sdk.setUser(userId: "original", sessionId: "session")
            let source = try content()
            let target = try content("target", step: 2)
            let opening = try await present(h, source, campaign: campaign([source, target]))
            opening.session.setValue(.string("raw"), for: "text")
            let task = Task {
                if pending {
                    await h.sdk.submitForm(try self.action(#"{"effect":"open_step","step":2}"#), opening: opening)
                }
            }
            if pending { await fulfillment(of: [try XCTUnwrap(reached)], timeout: 5) }
            switch actions.first {
            case "setUser": h.sdk.setUser(userId: "new", sessionId: "new")
            case "resetUser": try await h.sdk.resetUser()
            case "restoreUserId": try await h.sdk.restoreUserId("restored")
            default: h.sdk.setUser(userId: "original", sessionId: "session")
            }
            let before = opening.session.state["submitted"]
            await h.sdk.submitForm(try action(), opening: opening)
            if pending { resume?.resume(returning: target) }
            try await task.value
            if expected["formRemainsValid"] as? Bool == true {
                XCTAssertTrue(h.opening === opening, id)
                XCTAssertEqual(opening.session.state["submitted"], .string("true"), id)
                await close(h)
            } else {
                XCTAssertEqual(opening.session.state["submitted"], before, id)
                await until(id + " removed") { h.host.presentedViewController == nil }
                XCTAssertTrue(opening.session.isFinished, id)
                XCTAssertEqual(
                    h.events.filter { $0 is ContentCloseEvent }.count, expected["closeCallbacks"] as? Int, id)
                XCTAssertFalse(opening.session.isTransferring(owner: opening.id), id)
                let request = h.sdk.presentationGate.beginRequest(location: "/new", newScreen: true)
                XCTAssertNotNil(h.sdk.presentationGate.reserve(campaignId: "original-campaign", request: request), id)
            }
        }
    }
    @MainActor func testSharedLifecycleFormEffectOutcomeVectors() async throws {
        let ids: Set<String> = [
            "LIFE-008", "LIFE-010", "LIFE-011", "LIFE-012", "LIFE-013", "LIFE-014", "LIFE-015", "LIFE-016", "LIFE-017",
            "LIFE-018", "LIFE-052", "LIFE-105",
        ]
        for vector in try lifecycleVectors(ids) {
            let id = vector["id"] as! String
            let input = vector["input"] as! [String: Any]
            let expected = vector["expectedOutcome"] as! [String: Any]
            let outcome = input["stepOutcome"] as? String ?? (id == "LIFE-018" ? "dismiss" : "success")
            let reached: XCTestExpectation? =
                ["missing_target", "tooltip_target", "prepare_error", "prepare_null"].contains(outcome)
                ? nil : expectation(description: id + " preparation")
            var resume: CheckedContinuation<CampaignContent?, Never>?
            let preparation = InAppPreparation(timeout: outcome == "prepare_timeout" ? 0.02 : 5) { target, _ in
                if outcome == "prepare_error" { throw NSError(domain: "test", code: 1) }
                if outcome == "prepare_null" { return nil }
                reached?.fulfill()
                return await withCheckedContinuation { resume = $0 }
            }
            let h = Harness(preparation: preparation)
            defer { h.dispose() }
            let source = try content()
            let target = try content("target", step: 2, method: outcome == "tooltip_target" ? "tooltip" : "modal")
            let opening = try await present(
                h, source, campaign: campaign(outcome == "missing_target" ? [source] : [source, target]))
            opening.session.setValue(.string("raw"), for: "text")
            if input["presentationLockedAt"] as? String == "click" { h.sdk.lockPresentation() }
            let action = try self.action(#"{"effect":"open_step","step":2}"#)
            let submit = Task { await h.sdk.submitForm(action, opening: opening) }
            if !["missing_target", "tooltip_target", "prepare_error", "prepare_null"].contains(outcome) {
                await fulfillment(of: [try XCTUnwrap(reached)], timeout: 5)
                XCTAssertTrue(opening.session.isSubmitting, id)
                if input["presentationLockedAt"] as? String == "during_preparation" { h.sdk.lockPresentation() }
                if outcome == "dismiss" { await close(h) }
                if id == "LIFE-052" {
                    opening.session.setValue(.string("bad"), for: "text")
                    await h.sdk.submitForm(action, opening: opening)
                    XCTAssertEqual(opening.session.state["text"], .string("raw"), id)
                }
                if outcome != "prepare_timeout" { resume?.resume(returning: target) }
            }
            await submit.value
            if outcome == "prepare_timeout" { resume?.resume(returning: target) }
            XCTAssertFalse(opening.session.isSubmitting, id)
            XCTAssertFalse(opening.session.isTransferring(owner: opening.id), id)
            if expected["sourceVisible"] as? Bool == true {
                XCTAssertTrue(h.opening === opening, id)
                XCTAssertFalse(opening.session.isFinished, id)
            }
            if expected["destinationShown"] as? Bool == true || id == "LIFE-052" {
                let destination = try XCTUnwrap(h.opening, id)
                XCTAssertEqual(destination.content.contentId, "target", id)
                XCTAssertTrue(destination.session === opening.session, id)
                XCTAssertEqual(destination.session.state["text"], .string("raw"), id)
            }
            if outcome == "dismiss" { XCTAssertNil(h.host.presentedViewController, id) }
            // Callback delivery is asynchronous on the existing native API.
            if outcome == "dismiss" { await until(id + " callback") { h.events.contains { $0 is ContentCloseEvent } } }
            XCTAssertEqual(
                h.events.filter { $0 is ContentCloseEvent }.count, expected["sourceCloseCallbacks"] as? Int ?? 0, id)
            if let active = h.opening { await close(h, active.content.contentId) }
        }
    }
    @MainActor func testSharedOrdinarySuccessFixtureKeepsDestinationSubmittable() async throws {
        let vector = try XCTUnwrap(lifecycleVectors(["LIFE-108"]).first)
        let h = Harness()
        defer { h.dispose() }
        let source = try content()
        let target = try content("target", step: 2)
        let opening = try await present(h, source, campaign: campaign([source, target]))
        opening.session.setValue(.string("raw"), for: "text")
        h.sdk.onClickHandler(
            onClickModel: OnClickModel(action: .openStep, step: 2), content: source,
            campaign: opening.campaign, viewController: h.host, impressionSession: opening.impression,
            formOpening: opening, dismissCallback: { opening.presentation?.close() })
        await until("ordinary destination appeared") {
            h.opening?.content.contentId == "target" && h.opening?.appeared == true
        }
        let destination = try XCTUnwrap(h.opening)
        XCTAssertTrue(destination.session === opening.session)
        XCTAssertEqual(destination.session.state["text"], .string("raw"))
        XCTAssertTrue(destination.session.owns(destination.id), vector["id"] as! String)
        XCTAssertEqual(h.events.compactMap { $0 as? ContentCloseEvent }.count, 0,
                       "ordinary open_step replaces the source without close, including closeOnClick=true")
        await h.sdk.submitForm(try action(#"{"effect":"close"}"#), opening: destination)
        XCTAssertEqual(destination.session.finishReason, .submitted)
        XCTAssertNil(h.host.presentedViewController)
    }
    @MainActor func testSharedRotationFixtureKeepsControllerInputAndCloseCounts() async throws {
        guard #available(iOS 16.0, *) else { throw XCTSkip("Scene geometry requests require iOS16; real DeviceHub rotation covers installed runtimes") }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        // Normalize shared scene state, including when the simulator starts in landscape.
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { error in
            XCTFail("LIFE-053 initial portrait request: \(error)")
        }
        // defer starts restoration on every exit; async teardown waits for UIKit before the next test.
        addTeardownBlock { @MainActor [self] in
            await until("LIFE-053 restored portrait and completed transition") {
                scene.interfaceOrientation == .portrait && scene.windows.allSatisfy {
                    $0.rootViewController?.transitionCoordinator == nil
                }
            }
        }
        defer {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { error in
                XCTFail("LIFE-053 restore portrait request: \(error)")
            }
        }
        await until("LIFE-053 initial portrait") { scene.interfaceOrientation == .portrait }
        let vector = try XCTUnwrap(lifecycleVectors(["LIFE-053"]).first)
        let input = try XCTUnwrap(vector["input"] as? [String: Any])
        let expected = try XCTUnwrap(vector["expectedOutcome"] as? [String: Any])
        let methods = try XCTUnwrap(input["deliveryMethods"] as? [String])
        XCTAssertEqual(input["actions"] as? [String], ["type_text", "rotate"])
        for method in methods {
            let h = Harness(); defer { h.dispose() }
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            h.sdk.proxyUrl = server.url
            let object: [String: Any] = ["contentId": "rotation", "contentType": "native", "deliveryMethod": method,
                "variables": ["frameUI": ["container": ["style": ["padding": ["top": 20, "bottom": 20]]]],
                    "onClose": ["action": "close"],
                    "elements": [["type": "text-input", "attributeName": "text", "placeholder": "Feedback"]]],
                "events": [["type": "close", "urls": [server.url + "/close"]]]]
            let source = try FormDecoding.decode(CampaignContent.self, from: JSONSerialization.data(withJSONObject: object))
            let opening = try await present(h, source)
            opening.session.setValue(.string("typed"), for: "text")
            let controller = try XCTUnwrap(opening.controller)
            let scene = try XCTUnwrap(h.window.windowScene)
            let landscape = !scene.interfaceOrientation.isLandscape
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: landscape ? .landscapeLeft : .portrait)) { error in
                XCTFail("LIFE-053 \(method) geometry request: \(error)")
            }
            await until("LIFE-053 \(method) rotated") { scene.interfaceOrientation.isLandscape == landscape }
            await until("LIFE-053 \(method) transition finished") { controller.transitionCoordinator == nil }
            XCTAssertTrue(h.host.presentedViewController === controller, method)
            XCTAssertEqual(opening.presentation?.isOpen, expected["sourceOpen"] as? Bool, method)
            XCTAssertFalse(opening.session.isFinished, method)
            XCTAssertEqual(opening.session.state["text"], .string("typed"), method)
            XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, expected["closeCallbacks"] as? Int, method)
            XCTAssertEqual(server.recorded.filter { $0.path == "/close" }.count, expected["closeUrlsAttempts"] as? Int, method)
            XCTAssertEqual(server.recorded.filter { $0.path == "/event" }.count, expected["formEvents"] as? Int, method)
        }
    }

    @MainActor func testSharedMissingOrdinaryStepRespectsCloseOnClickAndCloseCounts() async throws {
        let vectors = try lifecycleVectors(["LIFE-123", "LIFE-124"])
        XCTAssertEqual(Set(vectors.compactMap { $0["id"] as? String }), ["LIFE-123", "LIFE-124"])
        for vector in vectors {
            let id = try XCTUnwrap(vector["id"] as? String)
            let input = try XCTUnwrap(vector["input"] as? [String: Any])
            let expected = try XCTUnwrap(vector["expectedOutcome"] as? [String: Any])
            XCTAssertEqual(input["formEffect"] as? Bool, false)
            for method in ["modal", "bottom_sheet", "full_screen"] {
                let h = Harness(); defer { h.dispose() }
                let server = try RecordingServer(); try await server.start(); defer { server.stop() }
                h.sdk.proxyUrl = server.url
                let object: [String: Any] = ["contentId": "missing-step", "contentType": "native", "deliveryMethod": method,
                    "variables": ["frameUI": ["container": ["style": ["padding": ["top": 20, "bottom": 20]]]],
                        "onClose": ["action": "close"],
                        "elements": [["type": "text-input", "attributeName": "text", "placeholder": "Feedback"]]],
                    "events": [["type": "close", "urls": [server.url + "/close"]]]]
                let source = try FormDecoding.decode(CampaignContent.self, from: JSONSerialization.data(withJSONObject: object))
                let opening = try await present(h, source)
                await until("\(id) source visible") { opening.impression?.hasFired == true }
                let presentation = try XCTUnwrap(opening.presentation)
                let controller = try XCTUnwrap(opening.controller)
                h.sdk.onClickHandler(onClickModel: OnClickModel(action: .openStep, step: input["step"] as? Int,
                    closeOnClick: try XCTUnwrap(input["closeOnClick"] as? Bool)), content: source,
                    campaign: opening.campaign, viewController: h.host, impressionSession: opening.impression,
                    formOpening: opening, dismissCallback: { opening.presentation?.close() })
                let removed = try XCTUnwrap(expected["sourceRemoved"] as? Bool)
                if removed {
                    await until("\(id) source removed") { h.host.presentedViewController == nil }
                    await until("\(id) close callback") { h.events.filter { $0 is ContentCloseEvent }.count == 1 }
                    _ = await server.waitFor(1)
                } else {
                    await Task.yield()
                    XCTAssertTrue(h.host.presentedViewController === controller, id)
                }
                XCTAssertEqual(!presentation.isOpen, expected["sourceRemoved"] as? Bool, method)
                XCTAssertEqual(opening.session.finishReason, removed ? .dismiss : nil, method)
                XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, expected["closeCallbacks"] as? Int, method)
                XCTAssertEqual(server.recorded.filter { $0.path == "/close" }.count, expected["closeUrlsAttempts"] as? Int, method)
                XCTAssertEqual(server.recorded.filter { $0.path == "/event" }.count, expected["formEvents"] as? Int, method)
            }
        }
    }

    @MainActor func testSharedNativeOrdinaryStepFailureFixturesFinishOnlyRemovedSource() async throws {
        for vector in try lifecycleVectors(["LIFE-111", "LIFE-122"]) {
            let id = vector["id"] as! String
            let expected = vector["expectedOutcome"] as! [String: Any]
            let h = Harness(preparation: id == "LIFE-122" ? InAppPreparation { _, _ in nil } : nil)
            defer { h.dispose() }
            let source = try content()
            let target = try content("target", step: 2)
            let opening = try await present(
                h, source, campaign: campaign(id == "LIFE-111" ? [source] : [source, target]))
            h.sdk.onClickHandler(
                onClickModel: OnClickModel(action: .openStep, step: 2, closeOnClick: true), content: source,
                campaign: opening.campaign, viewController: h.host, impressionSession: opening.impression,
                formOpening: opening, dismissCallback: { opening.presentation?.close() })
            await until(id + " finished") { opening.session.isFinished }
            XCTAssertNil(h.host.presentedViewController, id)
            XCTAssertEqual(opening.session.finishReason, .dismiss, id)
            XCTAssertEqual(expected["sessionFinished"] as? Bool, opening.session.isFinished, id)
            XCTAssertFalse(opening.session.isTransferring(owner: opening.id), id)
            if id == "LIFE-111" {
                await until(id + " callback") { h.events.filter { $0 is ContentCloseEvent }.count == 1 }
            } else {
                // Main 1.3.0 removes a replaced source without reporting close,
                // even when subsequent preparation rejects the destination.
                XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 0, id)
            }
        }
    }
    @MainActor func testAcceptedFormUsesOrdinaryFrozenOutboxAndOnlyFirstSubmitEventUrls() async throws {
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        let h = Harness()
        defer { h.dispose() }
        h.sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        h.sdk.setUser(userId: "original", sessionId: "original-session")
        let original = try content("slot", forms: false)
        let prepared = try content("prepared")
        let replacement = CampaignContent(
            contentId: prepared.contentId, deliveryMethod: .modal, contentType: "native",
            step: 0, variables: prepared.variables,
            events: [
                Event(type: .submitForm, urls: [server.url + "/submit-first"]),
                Event(type: .submitForm, urls: [server.url + "/submit-second"]),
            ])
        let opening = try await present(h, replacement, campaign: campaign([original]), binding: original)
        opening.session.setValue(.string(" raw"), for: "text")
        await h.sdk.submitForm(try action(), opening: opening)
        XCTAssertEqual(opening.session.state["submitted"], .string("true"))
        XCTAssertFalse(opening.session.isFinished)
        await until("first frozen event") { server.recorded.contains { $0.path == "/event" } }
        let body = try XCTUnwrap(server.recorded.first { $0.path == "/event" }?.body)
        let props = (body["data"] as? [[String: Any]])?.first?["customProps"] as? [String: String]
        XCTAssertEqual(
            props, ["text": " raw", "campaignId": "original-campaign", "experienceId": "original-experience"])
        XCTAssertEqual((body["ctx"] as? [String: Any])?["location"] as? String, "/original")
        XCTAssertEqual((body["user"] as? [String: Any])?["custom"] as? String, "original")
        let file = h.fixture.root.appendingPathComponent("events.json")
        await until("failed form event persisted with retry state") {
            guard let data = try? Data(contentsOf: file),
                  let entries = try? JSONDecoder().decode([OfflineEventQueue.Entry].self, from: data) else { return false }
            return entries.count == 1 && entries[0].attempts == 1
        }
        let stored = try JSONDecoder().decode([OfflineEventQueue.Entry].self, from: Data(contentsOf: file))
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(stored.first).body) as? NSDictionary, body as NSDictionary)
        await h.sdk.offlineEventQueue.stop()
        h.sdk.offlineEventQueue = EventQueueRegistry.makeQueue(fileURL: file, apiKey: h.fixture.apiKey)
        h.sdk.setUser(userId: "new", sessionId: "new-session")
        server.setResponseHandler { _ in .init(json: ["campaigns": []]) }
        await h.sdk.flushQueue()
        let attempts = server.recorded.filter { $0.path == "/event" }
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.last?.body as? NSDictionary, body as NSDictionary)
        let pending = await h.sdk.pendingDeliveries()
        XCTAssertEqual(pending, 0)
        await until("first submit URL") { server.recorded.contains { $0.path == "/submit-first" } }
        XCTAssertEqual(server.recorded.filter { $0.path == "/submit-first" }.count, 1)
        XCTAssertFalse(server.recorded.contains { $0.path == "/submit-second" || $0.path == "/choose" })
    }
    @MainActor func testQueueClearCancelsFormWaitingForSessionWithoutRollingBackAcceptedUI() async throws {
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let h = Harness()
        defer { h.dispose() }
        h.sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        try await h.sdk.resetUser()
        let sessions = GravityRepository.instance.sessionManager
        let owner = try await sessions.beginRequest(customUser: nil, generation: sessions.generation)
        let opening = try await present(h, content())
        opening.session.setValue(.string("raw"), for: "text")
        await h.sdk.submitForm(try action(), opening: opening)
        let persisted = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                FileManager.default.fileExists(atPath: h.fixture.root.appendingPathComponent("events.json").path)
            }, object: nil)
        await fulfillment(of: [persisted], timeout: 5)
        let pending = await h.sdk.pendingDeliveries()
        XCTAssertEqual(pending, 1)
        XCTAssertTrue(server.recorded.isEmpty)
        try await h.sdk.clearQueue()
        sessions.finish(owner)
        XCTAssertEqual(opening.session.state["submitted"], .string("true"))
        XCTAssertFalse(opening.session.isFinished)
        let sent = expectation(description: "cleared event is never sent")
        sent.isInverted = true
        server.setResponseHandler { _ in
            sent.fulfill()
            return .init(json: [:])
        }
        await fulfillment(of: [sent], timeout: 0.2)
        XCTAssertTrue(server.recorded.isEmpty)
        await close(h)
    }
    @MainActor func testSharedKeyboardEscapeAndAccessibilityFixturesUseNativeTextView() async throws {
        let vectors = try lifecycleVectors(["LIFE-085", "LIFE-088"])
        let spec =
            (vectors.first { $0["id"] as? String == "LIFE-088" }!["input"] as! [String: Any])["textInput"]
            as! [String: Any]
        var field = spec
        field["type"] = "text-input"
        field["attributeName"] = "answer"
        let element = try FormDecoding.decode(Element.self, from: JSONSerialization.data(withJSONObject: field))
        XCTAssertNotNil(element.formInput)
        let h = Harness()
        defer { h.dispose() }
        let source = CampaignContent(
            contentId: "root", deliveryMethod: .modal, contentType: "native", step: 0,
            variables: Variables(frameUI: FrameUI(container: Container()), elements: [element]))
        let opening = try await present(h, source)
        func inputs(_ view: UIView) -> [GravityFormTextView] {
            if let input = view as? GravityFormTextView { return [input] }
            return view.subviews.flatMap(inputs)
        }
        let controller = try XCTUnwrap(opening.controller)
        await until("native form input mounted") { !inputs(controller.view).isEmpty }
        let input = try XCTUnwrap(inputs(controller.view).first)
        XCTAssertEqual(input.accessibilityLabel, spec["placeholder"] as? String)
        XCTAssertTrue(input.accessibilityHint?.contains("0 / 10") == true)
        XCTAssertTrue(input.accessibilityHint?.contains("Минимум 2 символа") == true)
        XCTAssertFalse(opening.session.canSubmit([element]))
        XCTAssertTrue(input.becomeFirstResponder())
        XCTAssertTrue(input.isFirstResponder)
        let escape = try XCTUnwrap(input.keyCommands?.first { $0.input == UIKeyCommand.inputEscape })
        _ = input.perform(escape.action, with: escape)
        XCTAssertFalse(input.isFirstResponder)
        XCTAssertFalse(opening.session.isFinished)
        XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, 0)
        await close(h)
    }
    @MainActor func testExplicitCloseCommitsFirstReasonEvenWhenCloseOnClickIsFalse() async throws {
        let h = Harness()
        defer { h.dispose() }
        let source = try content()
        let opening = try await present(h, source)
        h.sdk.onClickHandler(
            onClickModel: OnClickModel(action: .close, closeOnClick: false), content: source,
            campaign: opening.campaign, viewController: h.host, formOpening: opening,
            dismissCallback: { opening.presentation?.close() })
        await until("explicit close") { h.host.presentedViewController == nil }
        XCTAssertEqual(opening.session.finishReason, .explicitClose)
        XCTAssertFalse(opening.session.finish(.dismiss))
        await until("one close callback") { h.events.filter { $0 is ContentCloseEvent }.count == 1 }
    }
    @MainActor func testIdentityDuringTerminalDismissalSuppressesLateNavigation() async throws {
        let h = Harness()
        defer { h.dispose() }
        let opening = try await present(h, content())
        opening.session.setValue(.string("raw"), for: "text")
        var replaced = false
        let observation = opening.session.objectWillChange.sink {
            if !replaced && opening.session.finishReason == .submitted {
                replaced = true
                h.sdk.setUser(userId: "replacement", sessionId: "session")
            }
        }
        await h.sdk.submitForm(try action(#"{"effect":"open_url","url":"https://example.invalid"}"#), opening: opening)
        await until("identity observer ran") { replaced }
        XCTAssertFalse(h.events.contains { $0 is FollowUrlEvent || $0 is ContentCloseEvent })
        withExtendedLifetime(observation) {}
    }
    @MainActor func testExternalUIKitDismissalDuringPreparationRejectsLateDestination() async throws {
        let reached = expectation(description: "pending native dismissal preparation")
        let ended = expectation(description: "late form transition ended")
        var resume: CheckedContinuation<CampaignContent?, Never>?
        let h = Harness(
            preparation: InAppPreparation { _, _ in
                reached.fulfill()
                return await withCheckedContinuation { resume = $0 }
            })
        defer { h.dispose() }
        let source = try content()
        let target = try content("target", step: 2)
        let opening = try await present(h, source, campaign: campaign([source, target]))
        opening.session.setValue(.string("raw"), for: "text")
        let task = Task {
            await h.sdk.submitForm(try self.action(#"{"effect":"open_step","step":2}"#), opening: opening)
            ended.fulfill()
        }
        await fulfillment(of: [reached], timeout: 5)
        h.host.dismiss(animated: true)
        XCTAssertTrue(opening.controller?.isBeingDismissed == true)
        resume?.resume(returning: target)
        await fulfillment(of: [ended], timeout: 5)
        task.cancel()
        await until("externally removed source") { h.host.presentedViewController == nil }
        XCTAssertEqual(opening.session.finishReason, .dismiss)
        await until("external close once") { h.events.filter { $0 is ContentCloseEvent }.count == 1 }
    }
    @MainActor func testTextInputAppliesWeightToConfiguredCustomFont() async throws {
        for (name, weight, bold) in [("Menlo-Regular", "700", true), ("Menlo-Bold", "400", false)] {
            let h = Harness(uiSettings: UISettings(fontName: name))
            defer { h.dispose() }
            let element = try FormDecoding.decode(
                Element.self,
                from: Data(
                    #"{"type":"text-input","attributeName":"answer","style":{"fontSize":20,"fontWeight":"\#(weight)"}}"#
                        .utf8))
            XCTAssertEqual(element.style.fontWeight, Double(weight))
            let source = CampaignContent(
                contentId: "root", deliveryMethod: .modal, contentType: "native", step: 0,
                variables: Variables(frameUI: FrameUI(container: Container()), elements: [element]))
            let opening = try await present(h, source)
            func inputs(_ view: UIView) -> [GravityFormTextView] {
                if let input = view as? GravityFormTextView { return [input] }
                return view.subviews.flatMap(inputs)
            }
            let controller = try XCTUnwrap(opening.controller)
            await until("custom-font text input mounted") { !inputs(controller.view).isEmpty }
            let input = try XCTUnwrap(inputs(controller.view).first)
            XCTAssertNotNil(h.sdk.customFont)
            XCTAssertEqual(input.font?.fontDescriptor.symbolicTraits.contains(.traitBold), bold)
            XCTAssertEqual(
                try XCTUnwrap(input.font?.pointSize), UIFontMetrics.default.scaledValue(for: 20), accuracy: 0.01)
            await close(h)
        }
    }
    @MainActor func testNativeTextViewEnforcesGraphemesAndRestoresSharedSession() throws {
        let element = try FormDecoding.decode(
            Element.self, from: Data(#"{"type":"text-input","attributeName":"text","maxLength":2}"#.utf8))
        let session = FormSession()
        let wrapper = NativeFormTextInput(
            input: try XCTUnwrap(element.formInput), style: element.style, session: session, description: "")
        let coordinator = wrapper.makeCoordinator()
        let view = GravityFormTextView()
        view.text = ""
        let raw = "👨‍👩‍👧‍👦a🇻🇳"
        XCTAssertFalse(
            coordinator.textView(view, shouldChangeTextIn: NSRange(location: 0, length: 0), replacementText: raw))
        XCTAssertEqual(view.text, "👨‍👩‍👧‍👦a")
        XCTAssertEqual(session.state["text"], .string("👨‍👩‍👧‍👦a"))
        session.finish(.dismiss)
        XCTAssertFalse(
            coordinator.textView(view, shouldChangeTextIn: NSRange(location: 0, length: 0), replacementText: "x"))
    }
}

extension FormPresentationTests {
    @MainActor func testSharedFormStepTargetFixturesKeepEditableSourceAndEmitOneEvent() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "form_step_targets", withExtension: "json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let vectors = try XCTUnwrap(root["vectors"] as? [[String: Any]])
        XCTAssertEqual(Set(vectors.compactMap { $0["id"] as? String }), Set((1...4).map { String(format: "FORM-STEP-%03d", $0) }))
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        server.setResponseHandler { _ in .init(json: [:]) }
        for vector in vectors {
            let id = try XCTUnwrap(vector["id"] as? String)
            let input = try XCTUnwrap(vector["input"] as? [String: Any])
            let expected = try XCTUnwrap(vector["expectedOutcome"] as? [String: Any])
            var preparationCalls = 0
            let h = Harness(preparation: InAppPreparation { value, _ in preparationCalls += 1; return value })
            defer { h.dispose() }
            h.sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            let source = try content()
            let target = try content("target", step: 2, method: XCTUnwrap(input["deliveryMethod"] as? String))
            let opening = try await present(h, source, campaign: campaign([source, target]))
            opening.session.setValue(.string("raw"), for: "text")
            let before = server.recorded.filter { $0.path == "/event" }.count
            let step = try XCTUnwrap(input["step"] as? Int)
            await h.sdk.submitForm(try action("{\"effect\":\"open_step\",\"step\":\(step)}"), opening: opening)
            await until(id + " event") { server.recorded.filter { $0.path == "/event" }.count == before + 1 }
            XCTAssertEqual(h.opening === opening, expected["sourceOpen"] as? Bool, id)
            XCTAssertEqual(server.recorded.filter { $0.path == "/event" }.count - before, expected["formEventsPerSubmit"] as? Int, id)
            XCTAssertEqual(h.events.filter { $0 is ContentCloseEvent }.count, expected["closeCallbacks"] as? Int, id)
            XCTAssertEqual(preparationCalls, expected["preparationCalls"] as? Int, id)
            opening.session.setValue(.string("edit"), for: "text")
            XCTAssertEqual(opening.session.state["text"] == .string("edit"), expected["editable"] as? Bool, id)
            await close(h)
        }
    }
}
