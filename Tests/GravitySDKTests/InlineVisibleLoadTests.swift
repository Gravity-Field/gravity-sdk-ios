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
    private func server(_ sdk: GravitySDK) async throws -> RecordingServer {
        let server = try RecordingServer(); try await server.start()
        sdk.setUser(userId: "first", sessionId: "session")
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let answer: [[String: Any]] = [["payload": [["campaignId": "same", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [[
            "contentId": "same", "contentType": "native", "deliveryMethod": "inline", "templateSystemName": "inline-1",
            "variables": ["onImpression": ["action": "impression"], "onVisibleImpression": ["action": "visible_impression"],
                "frameUI": ["container": ["style": ["size": ["width": 200, "height": 100]]]], "elements": [["type": "text", "text": "same"]]],
            "events": [["type": "impression", "urls": [server.url + "/i"]], ["type": "visible_impression", "urls": [server.url + "/v"]]]
        ]]]]]]
        server.setResponseHandler { request in .init(json: request.path == "/choose" ? ["data": answer] : [:]) }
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
