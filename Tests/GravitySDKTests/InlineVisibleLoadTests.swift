import XCTest
import SwiftUI
@testable import GravitySDK

@MainActor final class InlineVisibleLoadTests: XCTestCase {
    private enum Placement: CaseIterable { case uikit, swiftui, list }
    fileprivate struct Parameters {
        var page = PageContext(type: .other, data: [], location: "/original")
        var rules: [RtRule]?
    }
    private final class Mounted {
        let window = UIWindow(frame: UIScreen.main.bounds)
        var update: (Parameters) -> Void = { _ in }
        var scroll: () -> UIScrollView? = { nil }
        func close() { window.isHidden = true; window.rootViewController = nil }
        func remount() {
            let host = window.rootViewController
            window.rootViewController = nil
            window.rootViewController = host
            window.makeKeyAndVisible()
        }
    }

    private func mount(_ placement: Placement, _ parameters: Parameters) -> Mounted {
        let result = Mounted()
        let host: UIViewController
        if placement == .swiftui {
            let controller = UIHostingController(rootView: InlineVisibleRoot(parameters: parameters))
            result.update = { controller.rootView = InlineVisibleRoot(parameters: $0) }
            result.scroll = { self.scrolls(controller.view).first }
            host = controller
        } else {
            host = UIViewController()
            let scroll = UIScrollView(frame: UIScreen.main.bounds)
            scroll.contentSize = CGSize(width: 300, height: 2000)
            host.view.addSubview(scroll)
            let inline: UIView
            if placement == .uikit {
                let view = GravityInlineView(selector: "same", rules: parameters.rules)
                view.initialize(pageContext: parameters.page)
                result.update = { view.rules = $0.rules; view.initialize(pageContext: $0.page) }
                inline = view
            } else {
                let view = GravityInlineListView(groupSelector: "same", rules: parameters.rules)
                view.initialize(pageContext: parameters.page)
                result.update = { view.rules = $0.rules; view.initialize(pageContext: $0.page) }
                inline = view
            }
            inline.frame = CGRect(x: 20, y: 100, width: 220, height: 100)
            scroll.addSubview(inline)
            result.scroll = { scroll }
        }
        result.window.rootViewController = host
        result.window.makeKeyAndVisible()
        return result
    }

    private func scrolls(_ view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrolls($0) }
    }
    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), file: file, line: line)
    }
    private func count(_ path: String, _ server: RecordingServer) -> Int { server.recorded.filter { $0.path == path }.count }
    private func server(_ sdk: GravitySDK, visibleFailures: Int = 0, includeAcknowledgedURL: Bool = false) async throws -> RecordingServer {
        let server = try RecordingServer(); try await server.start()
        sdk.setUser(userId: "first", sessionId: "session")
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let answer: [[String: Any]] = [["payload": [["campaignId": "same", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [[
            "contentId": "same", "contentType": "native", "deliveryMethod": "inline", "templateSystemName": "inline-1",
            "variables": ["onImpression": ["action": "impression"], "onVisibleImpression": ["action": "visible_impression"],
                "frameUI": ["container": ["style": ["size": ["width": 200, "height": 100]]]], "elements": [["type": "text", "text": "same"]]],
            "events": [["type": "impression", "urls": [server.url + "/i"]], ["type": "visible_impression", "urls": [server.url + "/v"] + (includeAcknowledgedURL ? [server.url + "/ack"] : [])]]
        ]]]]]]
        var visibleAttempts = 0
        server.setResponseHandler { request in
            if request.path == "/v" {
                visibleAttempts += 1
                if visibleAttempts <= visibleFailures { return .init(json: [:], status: 503) }
            }
            return .init(json: request.path == "/choose" ? ["data": answer] : [:])
        }
        return server
    }

    func testContextAndRulesReloadEachSendTheirOwnRepeatedVisibleURL() async throws {
        for placement in Placement.allCases {
            for context in [true, false] {
                let fixture = TemporarySDKFixture(); var callbacks = 0
                let sdk = fixture.initialize { if $0 is ContentVisibleImpressionEvent { callbacks += 1 } }
                let server = try await server(sdk)
                defer { server.stop(); withExtendedLifetime(fixture) {} }
                var parameters = Parameters()
                let mounted = mount(placement, parameters); defer { mounted.close() }
                await wait { self.count("/v", server) == 1 && callbacks == 1 }
                if context { parameters.page = PageContext(type: .other, data: [], location: "/changed") }
                else { parameters.rules = [RtRule(type: "changed", conditions: [])] }
                mounted.update(parameters)
                await wait { self.count("/i", server) == 2 && callbacks == 2 }
                await wait { self.count("/v", server) == 2 }
                XCTAssertEqual(count("/choose", server), 2, "\(placement), context=\(context)")
            }
        }
    }

    func testSecondPlacementWithSameContentAndURLHasItsOwnVisibleImpression() async throws {
        for placement in Placement.allCases {
            let fixture = TemporarySDKFixture(); var callbacks = 0
            let sdk = fixture.initialize { if $0 is ContentVisibleImpressionEvent { callbacks += 1 } }
            let server = try await server(sdk)
            defer { server.stop(); withExtendedLifetime(fixture) {} }
            let first = mount(placement, Parameters()); defer { first.close() }
            await wait { self.count("/v", server) == 1 && callbacks == 1 }
            let second = mount(placement, Parameters()); defer { second.close() }
            await wait { self.count("/i", server) == 2 && callbacks == 2 }
            await wait { self.count("/v", server) == 2 }
        }
    }

    func testAnotherUserShowingSameContentAndURLHasItsOwnVisibleImpression() async throws {
        for placement in Placement.allCases {
            let fixture = TemporarySDKFixture(); var callbacks = 0
            let sdk = fixture.initialize { if $0 is ContentVisibleImpressionEvent { callbacks += 1 } }
            let server = try await server(sdk)
            defer { server.stop(); withExtendedLifetime(fixture) {} }
            let first = mount(placement, Parameters())
            await wait { self.count("/v", server) == 1 && callbacks == 1 }
            first.close()
            sdk.setUser(userId: "another", sessionId: "another-session")
            let second = mount(placement, Parameters()); defer { second.close() }
            await wait { self.count("/i", server) == 2 && callbacks == 2 }
            await wait { self.count("/v", server) == 2 }
            let lastChoose = server.recorded.last { $0.path == "/choose" }
            XCTAssertEqual((lastChoose?.body["user"] as? [String: Any])?["custom"] as? String, "another")
        }
    }

    func testHostAndSDKShareEachLoadWhicheverReportsFirst() async throws {
        for placement in Placement.allCases {
            for hostFirst in [false, true] {
                var loaded: ContentLoadEvent?, callbacks = 0
                let fixture = TemporarySDKFixture()
                let sdk = fixture.initialize { event in
                    if event is ContentVisibleImpressionEvent { callbacks += 1 }
                    if let event = event as? ContentLoadEvent {
                        loaded = event
                        if hostFirst {
                            GravitySDK.instance.sendContentEngagement(engagement: ContentVisibleImpressionEngagement(content: event.content, campaign: event.campaign))
                        }
                    }
                }
                let server = try await server(sdk)
                defer { server.stop(); withExtendedLifetime(fixture) {} }
                var parameters = Parameters()
                let mounted = mount(placement, parameters); defer { mounted.close() }
                for load in 1...2 {
                    if load == 2 {
                        parameters.page = PageContext(type: .other, data: [], location: "/reload")
                        mounted.update(parameters)
                    }
                    await wait { self.count("/i", server) == load && self.count("/v", server) >= load }
                    let event = try XCTUnwrap(loaded)
                    for _ in 0..<3 {
                        sdk.sendContentEngagement(engagement: ContentVisibleImpressionEngagement(content: event.content, campaign: event.campaign))
                    }
                    try await Task.sleep(nanoseconds: 200_000_000)
                    XCTAssertEqual(count("/v", server), load, "\(placement), hostFirst=\(hostFirst)")
                    XCTAssertEqual(callbacks, load)
                }
            }
        }
    }

    func testFailedVisibleDeliveryCanBeReportedAgainByHostOrSDK() async throws {
        for firstHost in [false, true] {
            for retryHost in [false, true] {
                let fixture = TemporarySDKFixture(); var callbacks = 0
                let sdk = fixture.initialize { if $0 is ContentVisibleImpressionEvent { callbacks += 1 } }
                let server = try await server(sdk, visibleFailures: 3, includeAcknowledgedURL: true)
                defer { server.stop(); withExtendedLifetime(fixture) {} }
                let failed = expectation(description: "First delivery exhausted its attempts")
                sdk.logListener = { _, message in
                    if message.contains("Visible impression delivery failed after retries") { failed.fulfill() }
                }
                let fetched = await sdk.getContentBySelector(selector: "same", pageContext: Parameters().page,
                    rules: nil, forInlinePlacement: true)
                let campaign = try XCTUnwrap(fetched?.data.first)
                let content = try XCTUnwrap(campaign.firstRootContent())
                func report(host: Bool) {
                    if host {
                        sdk.sendContentEngagement(engagement: ContentVisibleImpressionEngagement(content: content, campaign: campaign))
                    } else {
                        ContentEventService.instance.sendContentVisibleImpression(content, campaign)
                    }
                }
                report(host: firstHost)
                await fulfillment(of: [failed], timeout: 5)
                XCTAssertEqual(count("/v", server), 3)
                XCTAssertEqual(count("/ack", server), 1)
                XCTAssertEqual(callbacks, firstHost ? 0 : 1)
                report(host: retryHost)
                await wait { self.count("/v", server) == 4 }
                // Successful URLs remain acknowledged through the later report.
                XCTAssertEqual(count("/ack", server), 1)
                report(host: true)
                report(host: false)
                try await Task.sleep(nanoseconds: 150_000_000)
                XCTAssertEqual(count("/v", server), 4, "firstHost=\(firstHost), retryHost=\(retryHost)")
                XCTAssertEqual(count("/ack", server), 1)
                XCTAssertEqual(callbacks, 1, "The SDK callback is independent of server delivery")
            }
        }
    }

    func testCoalescedPlacementsKeepSeparateLoadsWhenHostAlsoReports() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture()
        var loaded: [ContentLoadEvent] = [], callbacks = 0
        let sdk = fixture.initialize(callback: { event in
            if let event = event as? ContentLoadEvent { loaded.append(event) }
            if event is ContentVisibleImpressionEvent { callbacks += 1 }
        }, repository: repo)
        let server = try await server(sdk)
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        let first = mount(.uikit, Parameters()); defer { first.close() }
        let second = mount(.uikit, Parameters()); defer { second.close() }
        try await awaitChooseWaiters(repo, 2); clock.advance(10)
        await wait { self.count("/v", server) == 2 && callbacks == 2 && loaded.count == 2 }
        for event in loaded {
            sdk.sendContentEngagement(engagement: ContentVisibleImpressionEngagement(content: event.content, campaign: event.campaign))
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(count("/choose", server), 1)
        XCTAssertEqual(count("/v", server), 2)
    }

    func testHostOnlyContentRetainsSharedURLDeduplicationAcrossFetches() async throws {
        let fixture = TemporarySDKFixture(); var callbacks = 0
        let sdk = fixture.initialize { if $0 is ContentVisibleImpressionEvent { callbacks += 1 } }
        let server = try await server(sdk)
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        for _ in 0..<2 {
            let fetched = await sdk.getContentBySelector(selector: "same", pageContext: Parameters().page)
            let response = try XCTUnwrap(fetched)
            let campaign = try XCTUnwrap(response.data.first)
            let content = try XCTUnwrap(campaign.firstRootContent())
            for _ in 0..<2 {
                sdk.sendContentEngagement(engagement: ContentVisibleImpressionEngagement(content: content, campaign: campaign))
            }
            await wait { self.count("/v", server) >= 1 }
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(count("/v", server), 1)
        XCTAssertEqual(callbacks, 0)
    }

    func testOneLoadSendsOnceAcrossScrollRemountAndRebuild() async throws {
        for placement in Placement.allCases {
            let fixture = TemporarySDKFixture(); var callbacks = 0
            let sdk = fixture.initialize { if $0 is ContentVisibleImpressionEvent { callbacks += 1 } }
            let server = try await server(sdk)
            defer { server.stop(); withExtendedLifetime(fixture) {} }
            let parameters = Parameters()
            let mounted = mount(placement, parameters); defer { mounted.close() }
            await wait { self.count("/v", server) == 1 && callbacks == 1 }
            mounted.scroll()?.setContentOffset(CGPoint(x: 0, y: 1000), animated: false)
            try await Task.sleep(nanoseconds: 150_000_000)
            mounted.scroll()?.setContentOffset(.zero, animated: false)
            mounted.remount()
            mounted.update(parameters)
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(count("/choose", server), 1)
            XCTAssertEqual(count("/v", server), 1)
            XCTAssertEqual(callbacks, 1)
        }
    }
}

private struct InlineVisibleRoot: View {
    let parameters: InlineVisibleLoadTests.Parameters
    var body: some View {
        ScrollView {
            GravityInlineSwiftUIView(selector: "same", pageContext: parameters.page, rules: parameters.rules)
                .frame(width: 220)
            Color.clear.frame(height: 1800)
        }
    }
}
