import XCTest
import SwiftUI
@testable import GravitySDK

final class InlinePlaceholderTests: XCTestCase {
    @MainActor func testUIKitPlacementsReloadPlaceholderAfterMount() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let page = PageContext(type: .other, data: [], location: "/placeholder-update")
        let contents: [[String: Any]] = [("a", 45), ("b", 75), ("default", 20)].map { id, height in
            var value: [String: Any] = ["contentId": id, "contentType": "test", "deliveryMethod": "inline",
                "variables": ["frameUI": ["container": ["style": ["size": ["height": height, "width": 200]]]],
                              "elements": [["type": "text", "text": id]]]]
            if id != "default" { value["placeholderId"] = id }
            return value
        }
        server.reset(content: [["payload": [["campaignId": "c", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": contents]]]])
        let view: UIView
        let update: (String?) -> Void
        let height: () -> CGFloat

        let inline = GravityInlineView(selector: "s", placeholderId: "a")
        inline.initialize(pageContext: page)
        view = inline
        update = { inline.placeholderId = $0 }
        height = { inline.intrinsicContentSize.height }
        let host = UIViewController()
        view.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(view)
        NSLayoutConstraint.activate([view.topAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.topAnchor),
            view.leadingAnchor.constraint(equalTo: host.view.leadingAnchor), view.widthAnchor.constraint(equalToConstant: 320)])
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        for (placeholder, expected): (String?, CGFloat) in [("a", 45), ("b", 75), (nil, 20), ("missing", 0)] {
            if placeholder != "a" { update(placeholder) }
            let rendered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in height() == expected }, object: nil)
            await fulfillment(of: [rendered], timeout: 3)
            XCTAssertEqual(height(), expected, "single")
        }
        XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 4)
        window.isHidden = true
        window.rootViewController = nil

    }
}

extension InlinePlaceholderTests {
    @MainActor func testSwiftUIPlaceholderChangeUsesNewOptionalIdForSelectedHeight() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        var contents: [[String: Any]] = []
        for (id, placeholder, height) in [("default", nil as String?, 40), ("named", "exists", 80)] {
            var content: [String: Any] = ["contentId": id, "deliveryMethod": "inline", "contentType": "native",
                "variables": ["frameUI": ["container": ["style": ["size": ["height": height]]]],
                              "elements": [["type": "text", "text": id]]]]
            if let placeholder { content["placeholderId"] = placeholder }
            contents.append(content)
        }
        server.reset(content: [["payload": [["campaignId": "c", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": contents]]]])
        func placement(_ id: String?) -> GravityInlineSwiftUIView {
            var view = GravityInlineSwiftUIView(selector: "s", pageContext: PageContext(type: .other, data: [], location: "/placeholder-change"))
            view.placeholderId = id
            return view
        }
        let hosting = UIHostingController(rootView: placement("missing"))
        if #available(iOS 16.4, *) { hosting.safeAreaRegions = [] }
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func height(_ expected: CGFloat) async {
            let rendered = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                hosting.view.layoutIfNeeded()
                return abs(hosting.sizeThatFits(in: CGSize(width: 320, height: 1000)).height - expected) < 0.5
            }, object: nil)
            await fulfillment(of: [rendered], timeout: 3)
            XCTAssertEqual(hosting.sizeThatFits(in: CGSize(width: 320, height: 1000)).height, expected, accuracy: 0.5)
        }
        _ = await server.waitFor(1)
        await height(0)
        hosting.rootView = placement("exists")
        _ = await server.waitFor(2)
        await height(80)
        hosting.rootView = placement("exists")
        _ = await server.waitFor(3, timeout: 0.1)
        XCTAssertEqual(server.recorded.count, 2, "equal IDs do not reload")
        hosting.rootView = placement(nil)
        _ = await server.waitFor(3)
        await height(40)
        hosting.rootView = placement("missing-again")
        _ = await server.waitFor(4)
        await height(0)
    }
}


extension InlinePlaceholderTests {
    func testSelectsFirstExactRootAcrossVariationsAndRejectsInvalidProducts() throws {
        func content(_ id: String, placeholder: Any?, step: Int? = nil, invalid: Bool = false) -> [String: Any] {
            var value: [String: Any] = ["contentId": id, "contentType": "native", "deliveryMethod": "inline"]
            value["placeholderId"] = placeholder; value["step"] = step
            if invalid { value["products"] = ["strategyId": "s", "fallback": false, "name": "empty", "pageNumber": 1, "countPages": 1, "slots": []] }
            return value
        }
        func campaign(_ roots: [[String: Any]]) throws -> Campaign {
            let variations = [[content("step", placeholder: "target", step: 0)], roots].enumerated().map { index, contents in
                ["campaignId": "c", "experienceId": "e", "variationId": String(index), "decisionId": "d", "contents": contents] as [String: Any]
            }
            return try JSONDecoder().decode(Campaign.self, from: JSONSerialization.data(withJSONObject: ["payload": variations]))
        }
        let roots = [content("wrong-case", placeholder: "Target"), content("first", placeholder: "target"),
                     content("second", placeholder: "target"), content("default", placeholder: nil)]
        let value = try campaign(roots)
        XCTAssertEqual(value.firstInlineRootContent(placeholderId: "target")?.contentId, "first")
        XCTAssertEqual(value.firstInlineRootContent()?.contentId, "default")
        XCTAssertNil(value.firstInlineRootContent(placeholderId: "missing"))
        XCTAssertNil(try campaign([content("invalid", placeholder: "target", invalid: true)] + roots)
            .firstInlineRootContent(placeholderId: "target"))
        XCTAssertEqual(try campaign([content("tolerant", placeholder: 42)]).firstInlineRootContent()?.contentId, "tolerant")
    }

    @MainActor func testNamedLoadCallbackAndWireParameters() async throws {
        let fixture = TemporarySDKFixture()
        var loaded: [CampaignContent] = []
        let sdk = fixture.initialize { event in
            if let event = event as? ContentLoadEvent { loaded.append(event.content) }
        }
        let server = try RecordingServer(); try await server.start(); defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let roots: [[String: Any]] = ["default", "target", "target"].enumerated().map { index, placeholder in
            ["contentId": String(index), "contentType": "native", "deliveryMethod": "inline", "placeholderId": placeholder]
        }
        server.reset(content: [["payload": [["campaignId": "c", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": roots]]]])
        for id in ["target", "missing"] {
            loaded = []
            _ = await sdk.getContentBySelector(selector: "s", pageContext: PageContext(type: .other, data: [], location: "/"),
                rules: nil, forInlinePlacement: true, placeholderId: id)
            let callback = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in loaded.count == 3 }, object: nil)
            await fulfillment(of: [callback], timeout: 2)
            XCTAssertEqual(loaded.map(\.contentId).sorted(), ["0", "1", "2"])
            XCTAssertEqual(loaded.filter { $0.inlineVisibleImpression != nil }.map(\.contentId), id == "target" ? ["1"] : [])
        }
        XCTAssertFalse(String(data: try XCTUnwrap(server.recorded.first).rawBody, encoding: .utf8)!.contains("placeholderId"))
        // Existing nil calls retain their original overloads.
        _ = GravityInlineView(selector: "s", rules: nil)
        _ = GravityInlineSwiftUIView(selector: "s", pageContext: PageContext(type: .other, data: [], location: "/"), rules: nil)
    }
}
