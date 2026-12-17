import XCTest
import UIKit
@testable import GravitySDK

final class UIKitInlineSelectorTests: XCTestCase {
    @MainActor func testConstructorSelectorsAreUsedWithoutPropertyChanges() async throws {
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        fixture.initialize(proxyUrl: server.url)
        let page = PageContext(type: .other, data: [], location: "/constructor")
        let single = GravityInlineView(selector: "single")
        let list = GravityInlineListView(groupSelector: "list")
        single.initialize(pageContext: page); list.initialize(pageContext: page)
        let host = UIViewController()
        for (index, view) in [single as UIView, list as UIView].enumerated() {
            view.frame = CGRect(x: 0, y: index * 120, width: 320, height: 100)
            host.view.addSubview(view)
        }
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        _ = await server.waitFor(2, timeout: 0.3)
        let items = server.recorded.flatMap { $0.body["data"] as? [[String: Any]] ?? [] }
        XCTAssertEqual(items.compactMap { $0["selector"] as? String }, ["single"])
        XCTAssertEqual(items.compactMap { $0["group"] as? String }, ["list"])
    }

    @MainActor func testChangedSelectorsRequestOnceAndRejectOldAnswers() async throws {
        for list in [false, true] {
            for delayed in [false, true] {
                let fixture = TemporarySDKFixture()
                let server = try RecordingServer(); try await server.start()
                defer { server.stop(); withExtendedLifetime(fixture) {} }
                let sdk = fixture.initialize(proxyUrl: server.url)
                sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
                let key = list ? "group" : "selector"
                server.setResponseHandler { request in
                    let item = (request.body["data"] as? [[String: Any]])?.first
                    let selector = item?[key] as? String ?? "missing"
                    return .init(json: ["data": [["payload": [["campaignId": "c", "experienceId": "e", "variationId": "v", "decisionId": "d",
                        "contents": [["contentId": selector, "contentType": "native", "deliveryMethod": "inline",
                            "variables": ["frameUI": ["container": ["style": ["size": ["height": selector == "new" ? 93 : 41]]]],
                                          "elements": [["type": "text", "text": selector]]]]]]]]]],
                        delay: delayed && selector == "old" ? 0.6 : 0)
                }
                let single = GravityInlineView(selector: "initial")
                let group = GravityInlineListView(groupSelector: "initial")
                let view: UIView = list ? group : single
                let change: (String) -> Void = { if list { group.groupSelector = $0 } else { single.selector = $0 } }
                let host = UIViewController()
                view.frame = CGRect(x: 0, y: 0, width: 320, height: 100)
                host.view.addSubview(view)
                let window = UIWindow(frame: UIScreen.main.bounds)
                window.rootViewController = host; window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil }
                change("old")
                try await Task.sleep(nanoseconds: 100_000_000)
                XCTAssertTrue(server.recorded.isEmpty, "Changing selector before initialize does not load")
                let page = PageContext(type: .other, data: [], location: "/selector")
                if list { group.initialize(pageContext: page) } else { single.initialize(pageContext: page) }
                _ = await server.waitFor(1)
                if !delayed { try await Task.sleep(nanoseconds: 250_000_000) }
                change("old")
                change("new")
                _ = await server.waitFor(2, timeout: 1)
                change("new")
                try await Task.sleep(nanoseconds: 800_000_000)
                let selectors = server.recorded.flatMap { ($0.body["data"] as? [[String: Any]] ?? []).compactMap { $0[key] as? String } }
                XCTAssertEqual(selectors, ["old", "new"], "list=\(list), delayed=\(delayed)")
                XCTAssertEqual(view.intrinsicContentSize.height, 93, "Only the new answer can set height: list=\(list), delayed=\(delayed)")
            }
        }
    }
}
