import XCTest
import UIKit
import SwiftUI
@testable import GravitySDK

final class SnackbarDurationTests: XCTestCase {
    private func content(_ duration: String?, frameParams: String? = nil, id: String = "snack", decoder: JSONDecoder = JSONDecoder()) throws -> CampaignContent {
        let params = frameParams.map { ",\"params\":\($0)" }
            ?? duration.map { ",\"params\":{\"duration\":\($0)}" } ?? ""
        return try decoder.decode(CampaignContent.self, from: Data("""
        {"contentId":"\(id)","contentType":"test","deliveryMethod":"snackbar","templateSystemName":"snackbar-1",
         "variables":{"frameUI":{"container":{}\(params)},"elements":[{"type":"text","text":"Snack"}]}}
        """.utf8))
    }

    func testDurationUsesSecondsWithSafeDefaultAndBounds() throws {
        for invalid: String? in [nil, "null"] {
            XCTAssertEqual(try content(invalid).snackbarDuration, 4)
        }
        for invalid in ["true", "false", "\"2\"", "{}", "[]", "0", "-1", "-1.9", "-0.5", "0.5"] {
            XCTAssertEqual(try content(invalid).snackbarDuration, 4, invalid)
        }
        XCTAssertEqual(try content("2").snackbarDuration, 2)
        XCTAssertEqual(try content("2.75").snackbarDuration, 2)
        XCTAssertEqual(try content("1e300").snackbarDuration, Double(Int64.max / 1_000_000_000))
        XCTAssertEqual(try content("9223372036854775807").snackbarDuration, Double(Int64.max / 1_000_000_000))
    }

    @MainActor func testInvalidDurationWarningsContainTypeAndContentIdWithoutRawValues() throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let messages = TestRequestRecorder<String>()
        sdk.setLogListener { level, message in
            if level == .error, message.contains("Invalid snackbar ") { messages.append(message) }
        }
        defer { sdk.setLogListener(nil) }

        let invalid: [(String, String)] = [
            ("\"PRIVATE-DURATION\"", "string"), ("true", "boolean"),
            ("{\"private-body\":\"secret\"}", "object"), ("[\"private-array\"]", "array"),
            ("0", "number"), ("-1", "number"), ("-0.5", "number"), ("0.5", "number")
        ]
        for (index, sample) in invalid.enumerated() {
            XCTAssertEqual(try content(sample.0, id: "invalid-\(index)").snackbarDuration, 4)
            XCTAssertEqual(messages.values.last,
                "[Snackbar] Invalid snackbar duration (\(sample.1)) for content invalid-\(index); using 4 s")
        }
        XCTAssertEqual(messages.values.count, invalid.count)

        for sample in ["null", "{}", "{\"duration\":null}"] {
            XCTAssertEqual(try content(nil, frameParams: sample).snackbarDuration, 4)
        }
        XCTAssertEqual(try content(nil).snackbarDuration, 4)
        XCTAssertEqual(try content("2.75").snackbarDuration, 2)
        XCTAssertEqual(try content("1e300").snackbarDuration, Double(Int64.max / 1_000_000_000))
        XCTAssertEqual(messages.values.count, invalid.count, "Defaults and valid numbers do not warn")

        for (sample, type) in [("[]", "array"), ("true", "boolean"), ("1", "number"), ("\"PRIVATE-PARAMS\"", "string")] {
            XCTAssertEqual(try content(nil, frameParams: sample).snackbarDuration, 4)
            XCTAssertEqual(messages.values.last,
                "[Snackbar] Invalid snackbar params (\(type)) for content snack; using 4 s")
        }
        XCTAssertEqual(messages.values.count, invalid.count + 4)

        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN")
        for sample in ["\"Infinity\"", "\"-Infinity\"", "\"NaN\""] {
            XCTAssertEqual(try content(sample, decoder: decoder).snackbarDuration, 4)
            XCTAssertEqual(messages.values.last,
                "[Snackbar] Invalid snackbar duration (number) for content snack; using 4 s")
        }
        XCTAssertEqual(messages.values.count, invalid.count + 7)
    }

    @MainActor func testZeroDurationUsesFourSecondDefaultAndReleasesPresentation() async throws {
        let fixture = TemporarySDKFixture()
        let closed = expectation(description: "invalid zero duration uses default timer")
        var closes = 0
        let sdk = fixture.initialize(callback: { event in
            if event is ContentCloseEvent { closes += 1; closed.fulfill() }
        })
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let started = ProcessInfo.processInfo.systemUptime
        XCTAssertTrue(sdk.showBackendContent(host, try content("0"), Campaign()))
        await fulfillment(of: [closed], timeout: 7)
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - started, 4)
        XCTAssertTrue(host.children.isEmpty)
        let dismissed = expectation(description: "already auto-dismissed")
        sdk.dismissInApp(contentId: "snack") { result in XCTAssertFalse(result); dismissed.fulfill() }
        await fulfillment(of: [dismissed], timeout: 2)
        XCTAssertEqual(closes, 1)
    }

    @MainActor func testEarlyCloseAndConfiguredTimerCannotDuplicateClose() async throws {
        let fixture = TemporarySDKFixture()
        let rendered = expectation(description: "first rendered snackbar frame")
        let closed = expectation(description: "early close callback")
        let extra = expectation(description: "no second close from timer")
        extra.isInverted = true
        var closes = 0
        let sdk = fixture.initialize(callback: { event in
            if event is ContentImpressionEvent { rendered.fulfill() }
            if event is ContentCloseEvent {
                closes += 1
                if closes == 1 { closed.fulfill() } else { extra.fulfill() }
            }
        })
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        XCTAssertTrue(sdk.showBackendContent(host, try content("1"), Campaign()))
        await fulfillment(of: [rendered], timeout: 2)
        let dismissed = expectation(description: "early physical dismissal")
        sdk.dismissInApp(contentId: "snack") { result in XCTAssertTrue(result); dismissed.fulfill() }
        await fulfillment(of: [closed, dismissed], timeout: 2)
        await fulfillment(of: [extra], timeout: 1.7)
        XCTAssertTrue(host.children.isEmpty)
        XCTAssertEqual(closes, 1)
    }

    @MainActor func testEarlyDismissalReleasesHostWithLongAndHugeDurations() async throws {
        for (duration, useButton) in [("3600", false), ("1e300", true)] {
            let fixture = TemporarySDKFixture()
            let rendered = expectation(description: "long-duration snackbar rendered")
            let closed = expectation(description: "long-duration snackbar closed early")
            let sdk = fixture.initialize(callback: { event in
                if event is ContentImpressionEvent { rendered.fulfill() }
                if event is ContentCloseEvent { closed.fulfill() }
            })
            var host: UIViewController? = UIViewController()
            let remainingHost = { [weak host] in host }
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            XCTAssertTrue(sdk.showBackendContent(host!, try content(duration), Campaign()))
            await fulfillment(of: [rendered], timeout: 3)
            let remainingHostingController = { [weak controller = host?.children.first] in controller }
            if useButton {
                try autoreleasepool {
                    let child = try XCTUnwrap(host?.children.first as? UIHostingController<GravitySnackbarContent>)
                    child.rootView.onClickCallback(OnClickModel(action: .close))
                }
            } else {
                sdk.dismissInApp(contentId: "snack") { XCTAssertTrue($0) }
            }
            await fulfillment(of: [closed], timeout: 3)
            XCTAssertTrue(host?.children.isEmpty == true)
            window.isHidden = true
            window.rootViewController = nil
            host = nil
            let released = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                remainingHost() == nil && remainingHostingController() == nil
            }, object: nil)
            await fulfillment(of: [released], timeout: 3)
            XCTAssertNil(remainingHost(), "The cancelled timer must release the host without waiting for its deadline")
            XCTAssertNil(remainingHostingController())
        }
    }

    @MainActor func testWindowRemovalWithoutSDKCloseStillAutoCloses() async throws {
        let fixture = TemporarySDKFixture()
        let rendered = expectation(description: "snackbar rendered before external removal")
        let closed = expectation(description: "offscreen snackbar still auto-closes")
        var closes = 0
        let sdk = fixture.initialize(callback: { event in
            if event is ContentImpressionEvent { rendered.fulfill() }
            if event is ContentCloseEvent { closes += 1; closed.fulfill() }
        })
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            for child in host.children.compactMap({ $0 as? UIHostingController<GravitySnackbarContent> }) {
                child.rootView.onDismiss()
            }
            window.isHidden = true
            window.rootViewController = nil
        }
        XCTAssertTrue(sdk.showBackendContent(host, try content("1"), Campaign()))
        await fulfillment(of: [rendered], timeout: 3)
        window.isHidden = true
        window.rootViewController = nil
        await fulfillment(of: [closed], timeout: 3)
        XCTAssertTrue(host.children.isEmpty)
        XCTAssertEqual(closes, 1)
    }

    @MainActor func testExplicitTimerCancellationPreventsLateAutoDismiss() async throws {
        let fixture = TemporarySDKFixture()
        let rendered = expectation(description: "standalone snackbar rendered")
        let lateDismiss = expectation(description: "cancelled timer must not call onDismiss")
        lateDismiss.isInverted = true
        let sdk = fixture.initialize(callback: { if $0 is ContentImpressionEvent { rendered.fulfill() } })
        let value = try content("1")
        let timer = SnackbarTimer()
        let view = GravitySnackbarContent(content: value, campaign: Campaign(),
            impressionSession: sdk.makeModalImpressionSession(value, Campaign()), dismissalTimer: timer,
            onClickCallback: { _ in }, onDismiss: { lateDismiss.fulfill() })
        let controller = UIHostingController(rootView: view)
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { timer.cancel(); window.isHidden = true; window.rootViewController = nil }
        await fulfillment(of: [rendered], timeout: 3)
        timer.cancel()
        await fulfillment(of: [lateDismiss], timeout: 2)
    }

    @MainActor func testCoveredSnackbarStillAutoClosesAndUnblocksOthers() async throws {
        let fixture = TemporarySDKFixture()
        let rendered = expectation(description: "first snackbar rendered before push")
        var closedIds: [String] = []
        let sdk = fixture.initialize(callback: { event in
            if let impression = event as? ContentImpressionEvent, impression.content.contentId == "covered" {
                rendered.fulfill()
            }
            if let close = event as? ContentCloseEvent { closedIds.append(close.content.contentId) }
        })
        let host = UIViewController()
        let next = UIViewController()
        let navigation = UINavigationController(rootViewController: host)
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        defer {
            for controller in [host, next] {
                for child in controller.children.compactMap({ $0 as? UIHostingController<GravitySnackbarContent> }) {
                    child.rootView.onDismiss()
                }
            }
            window.isHidden = true
            window.rootViewController = nil
        }
        let attached = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in host.viewIfLoaded?.window != nil }, object: nil)
        await fulfillment(of: [attached], timeout: 3)
        XCTAssertTrue(sdk.showBackendContent(host, try content("1", id: "covered"), Campaign(selector: "first")))
        await fulfillment(of: [rendered], timeout: 3)
        navigation.pushViewController(next, animated: false)
        let covered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            host.viewIfLoaded?.window == nil && next.viewIfLoaded?.window != nil
        }, object: nil)
        await fulfillment(of: [covered], timeout: 3)
        let interval = expectation(description: "four seconds covered")
        interval.isInverted = true
        await fulfillment(of: [interval], timeout: 4)
        XCTAssertEqual(closedIds, ["covered"], "The timer must close exactly once while navigation hides the host")
        XCTAssertTrue(host.children.isEmpty)
        XCTAssertTrue(sdk.showBackendContent(next, try content("10", id: "next"), Campaign(selector: "second")),
            "An expired covered snackbar must not block other campaigns")
    }

    @MainActor func testPoppedOpenSnackbarDoesNotRetainHost() async throws {
        let fixture = TemporarySDKFixture()
        let rendered = expectation(description: "open snackbar rendered before host pop")
        let sdk = fixture.initialize(callback: { if $0 is ContentImpressionEvent { rendered.fulfill() } })
        let root = UIViewController()
        var host: UIViewController? = UIViewController()
        let remainingHost = { [weak host] in host }
        let navigation = UINavigationController(rootViewController: root)
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        navigation.pushViewController(host!, animated: false)
        defer {
            for controller in [remainingHost(), root].compactMap({ $0 }) {
                for child in controller.children.compactMap({ $0 as? UIHostingController<GravitySnackbarContent> }) {
                    child.rootView.onDismiss()
                }
            }
            window.isHidden = true
            window.rootViewController = nil
        }
        let attached = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in host?.viewIfLoaded?.window != nil }, object: nil)
        await fulfillment(of: [attached], timeout: 3)
        XCTAssertTrue(sdk.showBackendContent(host!, try content("1e300"), Campaign()))
        await fulfillment(of: [rendered], timeout: 3)
        let remainingHostingController = { [weak controller = host?.children.first] in controller }
        navigation.popViewController(animated: false)
        host = nil
        let released = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            remainingHost() == nil && remainingHostingController() == nil
        }, object: nil)
        await fulfillment(of: [released], timeout: 3)
        XCTAssertNil(remainingHost(), "An open timer must not keep a popped screen alive")
        XCTAssertNil(remainingHostingController())
        XCTAssertTrue(sdk.showBackendContent(root, try content("10", id: "replacement"), Campaign()),
            "Releasing an opening must not leave a retained presentation in the registry")
    }

    @MainActor func testSecondSnackbarSkippedWhileFirstOpenKeepsFirstTimer() async throws {
        let fixture = TemporarySDKFixture()
        let rendered = expectation(description: "first snackbar rendered")
        let closed = expectation(description: "first snackbar keeps its one-second timer")
        var closedIds: [String] = []
        let sdk = fixture.initialize(callback: { event in
            if let impression = event as? ContentImpressionEvent, impression.content.contentId == "first-snack" {
                rendered.fulfill()
            }
            if let close = event as? ContentCloseEvent {
                closedIds.append(close.content.contentId)
                if closedIds == ["first-snack"] { closed.fulfill() }
            }
        })
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let first = try content("1", id: "first-snack")
        let second = try content("10", id: "second-snack")
        let firstCampaign = Campaign(payload: [CampaignVariation(campaignId: "first-campaign", experienceId: "e", variationId: "v", decisionId: "d")])
        let secondCampaign = Campaign(payload: [CampaignVariation(campaignId: "second-campaign", experienceId: "e", variationId: "v", decisionId: "d")])
        XCTAssertTrue(sdk.showBackendContent(host, first, firstCampaign))
        await fulfillment(of: [rendered], timeout: 2)
        let firstController = try XCTUnwrap(host.children.first)
        XCTAssertFalse(sdk.showBackendContent(host, second, secondCampaign))
        XCTAssertEqual(host.children.count, 1, "A skipped snackbar must not mount or start a timer")
        XCTAssertTrue(host.children.first === firstController)
        await fulfillment(of: [closed], timeout: 4)
        XCTAssertTrue(host.children.isEmpty)
        XCTAssertEqual(closedIds, ["first-snack"])
        let missing = expectation(description: "neither snackbar remains registered")
        missing.expectedFulfillmentCount = 2
        for id in [first.contentId, second.contentId] {
            sdk.dismissInApp(contentId: id) { result in XCTAssertFalse(result); missing.fulfill() }
        }
        await fulfillment(of: [missing], timeout: 2)
        XCTAssertEqual(closedIds, ["first-snack"])
    }

    @MainActor func testOpenStepSnackbarShowsWhilePreviousSnackbarIsOpen() async throws {
        let fixture = TemporarySDKFixture()
        let firstFrame = expectation(description: "first snackbar rendered")
        let stepFrame = expectation(description: "next-step snackbar rendered")
        let sdk = fixture.initialize(callback: { event in
            guard let impression = event as? ContentImpressionEvent else { return }
            if impression.content.contentId == "first-step" { firstFrame.fulfill() }
            if impression.content.contentId == "next-step" { stepFrame.fulfill() }
        })
        let first = try content("30", id: "first-step")
        let next = CampaignContent(contentId: "next-step", templateSystemName: .snackbar1,
            deliveryMethod: .snackBar, contentType: "test", step: 1,
            variables: try content("30").variables)
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "step-campaign",
            experienceId: "e", variationId: "v", decisionId: "d", contents: [first, next])])
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            for child in host.children.compactMap({ $0 as? UIHostingController<GravitySnackbarContent> }) {
                child.rootView.onDismiss()
            }
            window.isHidden = true
            window.rootViewController = nil
        }
        XCTAssertTrue(sdk.showBackendContent(host, first, campaign))
        await fulfillment(of: [firstFrame], timeout: 3)
        let firstController = try XCTUnwrap(host.children.first as? UIHostingController<GravitySnackbarContent>)
        firstController.rootView.onClickCallback(OnClickModel(action: .openStep, step: 1, closeOnClick: false))
        await fulfillment(of: [stepFrame], timeout: 3)
        XCTAssertEqual(host.children.count, 2)
        let nextController = try XCTUnwrap(host.children.compactMap { $0 as? UIHostingController<GravitySnackbarContent> }
            .first { $0.rootView.content.contentId == "next-step" })
        XCTAssertTrue(firstController.parent === host, "closeOnClick:false keeps the first step open")
        XCTAssertTrue(nextController.rootView.impressionSession === firstController.rootView.impressionSession)
    }

    @MainActor func testNewSnackbarOpeningSkipsOpenModalButSharedOpeningStepShows() throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let modal = CampaignContent(contentId: "modal-opening", deliveryMethod: .modal,
            contentType: "test", step: 0, variables: try content("30").variables)
        let step = CampaignContent(contentId: "shared-snackbar", templateSystemName: .snackbar1,
            deliveryMethod: .snackBar, contentType: "test", step: 1,
            variables: try content("30").variables)
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "modal-campaign",
            experienceId: "e", variationId: "v", decisionId: "d", contents: [modal, step])])
        let opening = sdk.makeModalImpressionSession(modal, campaign)
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            for child in host.children.compactMap({ $0 as? UIHostingController<GravitySnackbarContent> }) {
                child.rootView.onDismiss()
            }
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        XCTAssertTrue(sdk.showBackendContent(host, modal, campaign, impressionSession: opening))
        let modalController = try XCTUnwrap(host.presentedViewController)
        // The real modal is registered even while unhosted XCTest is completing UIKit's transition.
        let childrenBefore = host.children.count
        XCTAssertFalse(sdk.showBackendContent(host, try content("30", id: "new-snackbar"),
            Campaign(selector: "unrelated-opening")), "A direct request without an opening must obey the one-in-app gate")
        XCTAssertEqual(host.children.count, childrenBefore, "A skipped opening must not mount a snackbar")
        XCTAssertTrue(sdk.showBackendContent(host, step, campaign, impressionSession: opening),
            "A next step sharing the modal opening remains allowed")
        let stepController = try XCTUnwrap(host.children.compactMap { $0 as? UIHostingController<GravitySnackbarContent> }
            .first { $0.rootView.content.contentId == step.contentId })
        XCTAssertTrue(stepController.rootView.impressionSession === opening)
        XCTAssertTrue(host.presentedViewController === modalController)
    }

    @MainActor func testPreFrameDismissAndConfiguredTimerSendNoClose() async throws {
        let fixture = TemporarySDKFixture()
        let unexpected = expectation(description: "no impression or close before a visible frame")
        unexpected.isInverted = true
        var closes = 0
        let sdk = fixture.initialize(callback: { event in
            if event is ContentImpressionEvent || event is ContentCloseEvent { unexpected.fulfill() }
            if event is ContentCloseEvent { closes += 1 }
        })
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.alpha = 0 // Deterministically prevents any visible frame, even on a slow run.
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        XCTAssertTrue(sdk.showBackendContent(host, try content("1"), Campaign()))
        let dismissed = expectation(description: "pre-frame physical dismissal")
        sdk.dismissInApp(contentId: "snack") { result in XCTAssertTrue(result); dismissed.fulfill() }
        await fulfillment(of: [dismissed], timeout: 2)
        await fulfillment(of: [unexpected], timeout: 1.7)
        XCTAssertTrue(host.children.isEmpty)
        XCTAssertEqual(closes, 0)
    }

}

extension SnackbarDurationTests {
    @MainActor func testInvalidStringDurationIsShownForFourSeconds() async throws {
        let fixture = TemporarySDKFixture()
        let closed = expectation(description: "nonnumeric duration is shown with the default timer")
        let sdk = fixture.initialize(callback: { if $0 is ContentCloseEvent { closed.fulfill() } })
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let started = ProcessInfo.processInfo.systemUptime
        XCTAssertTrue(sdk.showBackendContent(host, try content("\"2\""), Campaign()))
        await fulfillment(of: [closed], timeout: 7)
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime - started, 4)
        XCTAssertTrue(host.children.isEmpty)
    }

    @MainActor func testStringDurationFromChooseReturnsContentAndWarnsWhenUsed() async throws {
        let savedUID = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(savedUID, forKey: "gravity_user_id") }
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let messages = TestRequestRecorder<String>()
        sdk.setLogListener { level, message in
            if level == .error, message.contains("Invalid snackbar duration") { messages.append(message) }
        }
        defer { sdk.setLogListener(nil) }
        let raw = try JSONSerialization.jsonObject(with: Data("""
        {"data":[{"payload":[{"campaignId":"wire-campaign","experienceId":"e","variationId":"v","decisionId":"d",
          "contents":[{"contentId":"wire-snack","contentType":"test","deliveryMethod":"snackbar","templateSystemName":"snackbar-1",
          "variables":{"frameUI":{"container":{},"params":{"duration":"PRIVATE-DURATION"}},"elements":[{"type":"text","text":"Snack"}]}}]}]}]}
        """.utf8)) as! [String: Any]
        server.setResponseHandler { _ in .init(json: raw) }
        let response = await sdk.getContentBySelector(selector: "duration", pageContext: PageContext(type: .other, data: [], location: "/duration"))
        let returned = try XCTUnwrap(response?.data.first?.payload.first?.contents.first)
        XCTAssertEqual(returned.contentId, "wire-snack")
        XCTAssertEqual(returned.snackbarDuration, 4)
        XCTAssertEqual(messages.values, ["[Snackbar] Invalid snackbar duration (string) for content wire-snack; using 4 s"])
        XCTAssertEqual(server.recorded.map(\.path), ["/choose"])
    }
}
