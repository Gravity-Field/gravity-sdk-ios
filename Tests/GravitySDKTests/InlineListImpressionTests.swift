import XCTest
import SwiftUI
import UIKit
@testable import GravitySDK

@MainActor final class InlineListImpressionTests: XCTestCase {
    func testActualListTracksMountedCardsAndClippedVisibilityOncePerLoad() async throws {
        let fixture = TemporarySDKFixture()
        var impressions: [String: Int] = [:], visible: [String: Int] = [:]
        let sdk = fixture.initialize { event in
            if let event = event as? ContentImpressionEvent { impressions[event.content.contentId, default: 0] += 1 }
            if let event = event as? ContentVisibleImpressionEvent { visible[event.content.contentId, default: 0] += 1 }
        }
        sdk.setUser(userId: "list-user", sessionId: "list-session")
        let server = try RecordingServer(); try await server.start(); defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let campaigns: [[String: Any]] = ["a", "b", "c"].map { id in
            ["payload": [["campaignId": "campaign-" + id, "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [[
                "contentId": id, "deliveryMethod": "inline", "contentType": "native",
                "variables": ["onImpression": ["action": "impression"], "onVisibleImpression": ["action": "visible_impression"],
                    "frameUI": ["container": ["style": ["size": ["width": 200, "height": 100], "backgroundColor": "#00FF00"]]],
                    "elements": [["type": "text", "text": id]]],
                "events": [["type": "impression", "urls": [server.url + "/i/" + id]],
                           ["type": "visible_impression", "urls": [server.url + "/v/" + id]]]
            ]]]]]
        }
        server.reset(content: campaigns)
        let parent = UIViewController(); let inline = GravityInlineListView(groupSelector: "list")
        parent.view.addSubview(inline); inline.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([inline.leadingAnchor.constraint(equalTo: parent.view.leadingAnchor, constant: 20),
            inline.topAnchor.constraint(equalTo: parent.view.safeAreaLayoutGuide.topAnchor, constant: 20),
            inline.widthAnchor.constraint(equalToConstant: 200)])
        inline.initialize(pageContext: PageContext(type: .other, data: [], location: "/list"))
        let window = UIWindow(frame: UIScreen.main.bounds); window.rootViewController = parent; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
        let loaded = await eventually { visible["a"] == 1 }
        XCTAssertTrue(loaded, "First mounted card sends both impressions")
        XCTAssertEqual(impressions["a"], 1)
        XCTAssertEqual(visible["b", default: 0], 0, "Window-visible but clipped sibling must not count")
        let scroll = try XCTUnwrap(scrollViews(in: inline).first)
        scroll.setContentOffset(CGPoint(x: 98, y: 0), animated: false)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(visible["b", default: 0], 0, "49% is insufficient")
        scroll.setContentOffset(CGPoint(x: 100, y: 0), animated: false)
        let half = await eventually { visible["b"] == 1 }
        XCTAssertTrue(half, "Exactly50% qualifies")
        scroll.setContentOffset(CGPoint(x: 400, y: 0), animated: false)
        let last = await eventually { visible["c"] == 1 }; XCTAssertTrue(last)
        scroll.setContentOffset(.zero, animated: false)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(impressions["a"], 1); XCTAssertEqual(visible["a"], 1)
        inline.removeFromSuperview(); parent.view.addSubview(inline)
        NSLayoutConstraint.activate([inline.leadingAnchor.constraint(equalTo: parent.view.leadingAnchor, constant: 20),
            inline.topAnchor.constraint(equalTo: parent.view.safeAreaLayoutGuide.topAnchor, constant: 20),
            inline.widthAnchor.constraint(equalToConstant: 200)])
        parent.view.layoutIfNeeded(); try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(impressions["a"], 1); XCTAssertEqual(visible["a"], 1)
        let requests = await server.waitFor(7)
        XCTAssertEqual(requests.filter { $0.path == "/i/a" }.count, 1)
        XCTAssertEqual(requests.filter { $0.path == "/v/a" }.count, 1)
        inline.rules = [RtRule(type: "new-load", conditions: [])]
        let reloaded = await eventually { impressions["a"] == 2 && visible["a"] == 2 }
        XCTAssertTrue(reloaded, "A new choose creates a new card-impression lifetime")
        let repeatedWire = await eventually { server.recorded.filter { $0.path == "/v/a" }.count == 2 }
        XCTAssertTrue(repeatedWire, "A new load sends the visible URL again even when the URL is unchanged")
    }

    func testMissingUnknownAndUnmatchedHooksDoNotTrack() async throws {
        for mode in ["missing", "unknown", "unmatched"] {
            let fixture = TemporarySDKFixture(); var count = 0
            let sdk = fixture.initialize { event in
                if event is ContentImpressionEvent || event is ContentVisibleImpressionEvent { count += 1 }
            }
            sdk.setUser(userId: "hooks", sessionId: "hooks-session")
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            var variables: [String: Any] = ["frameUI": ["container": ["style": ["size": ["width": 200, "height": 100]]]],
                                          "elements": [["type": "text", "text": mode]]]
            if mode != "missing" {
                variables["onImpression"] = ["action": mode == "unknown" ? "future" : "impression"]
                variables["onVisibleImpression"] = ["action": mode == "unknown" ? "future" : "visible_impression"]
            }
            let events: [[String: Any]] = mode == "unmatched" ? [] : [["type": mode == "unknown" ? "future" : "impression", "urls": [server.url + "/unexpected"]]]
            server.reset(content: [["payload": [["campaignId": "hooks", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [[
                "contentId": mode, "contentType": "native", "deliveryMethod": "inline", "variables": variables, "events": events
            ]]]]]])
            let host = UIViewController(); let inline = GravityInlineListView(groupSelector: mode)
            host.view.addSubview(inline); inline.frame = CGRect(x: 20, y: 100, width: 200, height: 100)
            inline.initialize(pageContext: PageContext(type: .other, data: [], location: "/hooks"))
            let window = UIWindow(frame: UIScreen.main.bounds); window.rootViewController = host; window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
            _ = await server.waitFor(1)
            let rendered = await eventually { inline.intrinsicContentSize.height == 100 }; XCTAssertTrue(rendered)
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertEqual(count, 0, mode)
        }
    }

    func testDetachedCardBeforeFirstFrameDoesNotTrack() async {
        let unexpected = expectation(description: "Detached card has no first-frame impression")
        unexpected.isInverted = true
        let session = InlineListCardImpressions(onImpression: { unexpected.fulfill() }, onVisible: { unexpected.fulfill() })
        let lifecycle = InlinePlacementLifecycle.LifecycleView()
        lifecycle.onMount = { session.firstFrame() }
        let host = UIViewController(); host.view.addSubview(lifecycle)
        let window = UIWindow(frame: UIScreen.main.bounds); window.rootViewController = host; window.makeKeyAndVisible()
        lifecycle.removeFromSuperview()
        await fulfillment(of: [unexpected], timeout: 0.15)
        window.isHidden = true; window.rootViewController = nil
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        return condition()
    }
    private func scrollViews(in view: UIView) -> [UIScrollView] {
        (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }
}
