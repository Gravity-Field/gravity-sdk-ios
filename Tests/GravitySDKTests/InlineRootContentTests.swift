import XCTest
import SwiftUI
import UIKit
@testable import GravitySDK

@MainActor final class InlineRootContentTests: XCTestCase {
    private enum Placement: CaseIterable { case uikit, swiftui, list }
    private let page = PageContext(type: .other, data: [], location: "/inline-root")

    private func content(_ id: String, step: Int? = nil, height: Int = 100) -> [String: Any] {
        var result: [String: Any] = ["contentId": id, "contentType": "native", "deliveryMethod": step == nil ? "inline" : "bottom_sheet",
            "variables": ["frameUI": ["container": ["style": ["size": ["width": 200, "height": height], "backgroundColor": step == nil ? "#00FF00" : "#FF0000"]]],
                "elements": [["type": "text", "text": id]]]]
        if let step { result["step"] = step }
        return result
    }

    private func answer(_ contents: [[String: Any]], base: String) -> [[String: Any]] {
        let contents = contents.map { content in
            var content = content
            if var variables = content["variables"] as? [String: Any], let id = content["contentId"] as? String {
                variables["onImpression"] = ["action": "impression"]
                variables["onVisibleImpression"] = ["action": "visible_impression"]
                content["variables"] = variables
                content["events"] = [["type": "impression", "urls": [base + "/i/" + id]],
                    ["type": "visible_impression", "urls": [base + "/v/" + id]]]
            }
            return content
        }
        return [["payload": [["campaignId": "campaign", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": contents]]]]
    }

    @MainActor private final class Mounted {
        let window = UIWindow(frame: UIScreen.main.bounds)
        let view: UIView
        let refresh: () -> Void
        let fittingHeight: (() -> CGFloat)?
        init(host: UIViewController, view: UIView, fittingHeight: (() -> CGFloat)? = nil, refresh: @escaping () -> Void) {
            self.view = view; self.refresh = refresh; self.fittingHeight = fittingHeight
            window.rootViewController = host; window.makeKeyAndVisible()
        }
        func remount() {
            let host = window.rootViewController
            window.rootViewController = nil; window.rootViewController = host; window.makeKeyAndVisible()
        }
        func close() { window.isHidden = true; window.rootViewController = nil }
    }

    private func mount(_ placement: Placement) -> Mounted {
        if placement == .swiftui {
            let host = UIHostingController(rootView: GravityInlineSwiftUIView(selector: "root", pageContext: page))
            return Mounted(host: host, view: host.view, fittingHeight: {
                host.sizeThatFits(in: CGSize(width: 200, height: 800)).height - host.view.safeAreaInsets.top - host.view.safeAreaInsets.bottom
            }, refresh: {
                host.rootView = GravityInlineSwiftUIView(selector: "root", pageContext: self.page)
            })
        }
        let host = UIViewController()
        let view: UIView
        let refresh: () -> Void
        if placement == .uikit {
            let inline = GravityInlineView(selector: "root")
            refresh = { inline.initialize(pageContext: self.page) }; refresh(); view = inline
        } else {
            let inline = GravityInlineListView(groupSelector: "root")
            refresh = { inline.initialize(pageContext: self.page) }; refresh(); view = inline
        }
        host.view.addSubview(view); view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([view.topAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.topAnchor, constant: 20),
            view.leadingAnchor.constraint(equalTo: host.view.leadingAnchor, constant: 20), view.widthAnchor.constraint(equalToConstant: 200)])
        return Mounted(host: host, view: view, refresh: refresh)
    }

    private func hasRootBackground(_ view: UIView) -> Bool {
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { context in
            view.layer.render(in: context.cgContext)
        }
        guard let image = image.cgImage else { return false }
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let hasGreen = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return stride(from: 0, to: buffer.count, by: 4).contains { offset in
                buffer[offset] < 30 && buffer[offset + 1] > 220 && buffer[offset + 2] < 30
            }
        }
        return hasGreen
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testEveryPlacementKeepsFirstRootForRenderingHeightAndImpressionsAfterRemount() async throws {
        try await assertRootSelection(acrossVariations: false)
    }

    func testEveryPlacementFindsFirstRootAfterStepOnlyVariation() async throws {
        try await assertRootSelection(acrossVariations: true)
    }

    private func assertRootSelection(acrossVariations: Bool) async throws {
        for placement in [Placement.uikit, .swiftui] {
            let fixture = TemporarySDKFixture()
            var impressions: [String] = [], visible: [String] = []
            let sdk = fixture.initialize { event in
                if let event = event as? ContentImpressionEvent { impressions.append(event.content.contentId) }
                if let event = event as? ContentVisibleImpressionEvent { visible.append(event.content.contentId) }
            }
            sdk.setUser(userId: "root-user", sessionId: "root-session")
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            var campaigns = answer([content("step-one", step: 1, height: 310), content("step-zero", step: 0, height: 320),
                ["contentId": "malformed"], content("first-root"), content("second-root", height: 220)], base: server.url)
            if acrossVariations {
                let variation = (campaigns[0]["payload"] as! [[String: Any]])[0]
                let contents = variation["contents"] as! [[String: Any]]
                var steps = variation, roots = variation
                steps["contents"] = Array(contents.prefix(2))
                roots["contents"] = Array(contents.dropFirst(2))
                roots["variationId"] = "later"
                campaigns[0]["payload"] = [steps, roots]
            }
            server.reset(content: campaigns)
            let mounted = mount(placement); defer { mounted.close(); withExtendedLifetime(fixture) {} }
            await wait { !impressions.isEmpty && !visible.isEmpty }
            XCTAssertEqual(impressions, ["first-root"], "\(placement)")
            XCTAssertEqual(visible, ["first-root"], "\(placement)")
            XCTAssertEqual(mounted.fittingHeight?() ?? mounted.view.intrinsicContentSize.height, 100, accuracy: 0.5, "\(placement)")
            if placement != .list { await wait { self.hasRootBackground(mounted.view) } }
            mounted.refresh(); mounted.remount()
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 1, "\(placement)")
            XCTAssertEqual(visible, ["first-root"], "Recreated tracker retains root visibility for \(placement)")
            XCTAssertTrue(impressions.allSatisfy { $0 == "first-root" })
            XCTAssertEqual(impressions.count, 1)
        }
    }

    func testEveryPlacementRejectsEmptyProductsIncludingCompanionElements() async throws {
        for placement in Placement.allCases {
            for slots in [nil, NSNull(), []] as [Any?] {
                for companion in [false, true] {
                    let fixture = TemporarySDKFixture()
                    var loads = 0, impressions = 0
                    let sdk = fixture.initialize { event in
                        if event is ContentLoadEvent { loads += 1 }
                        if event is ContentImpressionEvent || event is ContentVisibleImpressionEvent || event is ProductImpressionEvent { impressions += 1 }
                    }
                    let server = try RecordingServer(); try await server.start(); defer { server.stop() }
                    sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
                    var empty = content("empty")
                    var products: [String: Any] = ["strategyId": "s", "fallback": false]
                    products["slots"] = slots
                    empty["products"] = products
                    var variables = empty["variables"] as! [String: Any]
                    variables["onLoad"] = ["action": "load"]
                    variables["elements"] = companion ? [["type": "products_container"], ["type": "text", "text": "companion"]] : [["type": "products_container"]]
                    empty["variables"] = variables
                    var campaigns = answer([empty], base: server.url)
                    var variation = (campaigns[0]["payload"] as! [[String: Any]])[0]
                    var loadedContent = (variation["contents"] as! [[String: Any]])[0]
                    var events = loadedContent["events"] as! [[String: Any]]
                    events.append(["type": "load", "urls": [server.url + "/load"]])
                    loadedContent["events"] = events; variation["contents"] = [loadedContent]; campaigns[0]["payload"] = [variation]
                    server.reset(content: campaigns)
                    let mounted = mount(placement); defer { mounted.close(); withExtendedLifetime(fixture) {} }
                    await wait { loads == 1 && server.recorded.contains { $0.path == "/load" } }
                    try await Task.sleep(nanoseconds: 150_000_000)
                    XCTAssertEqual(impressions, 0, "\(placement), companion=\(companion)")
                    XCTAssertEqual(mounted.fittingHeight?() ?? mounted.view.intrinsicContentSize.height, 0, accuracy: 0.5)
                    XCTAssertFalse(server.recorded.contains { $0.path.hasPrefix("/i/") || $0.path.hasPrefix("/v/") })
                }
            }
        }
    }

    func testNullProductsRemainsValidInEveryPlacement() async throws {
        for placement in Placement.allCases {
            let fixture = TemporarySDKFixture(); var visible = 0
            let sdk = fixture.initialize { if $0 is ContentVisibleImpressionEvent { visible += 1 } }
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            var root = content("valid"); root["products"] = NSNull()
            server.reset(content: answer([root], base: server.url))
            let mounted = mount(placement); defer { mounted.close(); withExtendedLifetime(fixture) {} }
            await wait { visible == 1 && server.recorded.contains { $0.path == "/v/valid" } && server.recorded.contains { $0.path == "/i/valid" } }
            XCTAssertEqual(mounted.fittingHeight?() ?? mounted.view.intrinsicContentSize.height, 100, accuracy: 0.5)
        }
    }

    func testListKeepsValidCampaignBesideRejectedEmptyProducts() async throws {
        let fixture = TemporarySDKFixture(); var visible: [String] = []
        let sdk = fixture.initialize { if let event = $0 as? ContentVisibleImpressionEvent { visible.append(event.content.contentId) } }
        let server = try RecordingServer(); try await server.start(); defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        var empty = content("empty", height: 300)
        empty["products"] = ["strategyId": "s", "fallback": false, "slots": []]
        server.reset(content: answer([empty], base: server.url) + answer([content("valid")], base: server.url))
        let mounted = mount(.list); defer { mounted.close(); withExtendedLifetime(fixture) {} }
        await wait { visible == ["valid"] && server.recorded.contains { $0.path == "/v/valid" } && server.recorded.contains { $0.path == "/i/valid" } }
        XCTAssertEqual(mounted.view.intrinsicContentSize.height, 100, accuracy: 0.5)
    }

    func testListIncludesEveryValidRootAcrossPayloadsAndStablySortsByIndex() async throws {
        let fixture = TemporarySDKFixture()
        var visible: [String] = [], impressions: [String: Int] = [:], loaded: [ContentLoadEvent] = []
        let sdk = fixture.initialize { event in
            if let event = event as? ContentVisibleImpressionEvent { visible.append(event.content.contentId) }
            if let event = event as? ContentImpressionEvent { impressions[event.content.contentId, default: 0] += 1 }
            if let event = event as? ContentLoadEvent { loaded.append(event) }
        }
        let server = try RecordingServer(); try await server.start(); defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        func ranked(_ id: String, index: Any?) -> [String: Any] {
            var card = content(id)
            var variables = card["variables"] as! [String: Any]
            variables["index"] = index
            card["variables"] = variables
            return card
        }
        var empty = content("empty", height: 300)
        empty["products"] = ["strategyId": "s", "fallback": false, "slots": []]
        var campaigns = answer([empty, ranked("last", index: 2), content("step", step: 0), ranked("null", index: NSNull())], base: server.url)
        let later = answer([ranked("first", index: -1), ranked("missing", index: nil)], base: server.url)
        campaigns[0]["payload"] = (campaigns[0]["payload"] as! [[String: Any]]) + (later[0]["payload"] as! [[String: Any]])
        campaigns += answer([ranked("tie", index: 0)], base: server.url)
        server.reset(content: campaigns)
        let mounted = mount(.list); defer { mounted.close(); withExtendedLifetime(fixture) {} }
        await wait { visible == ["first"] }
        XCTAssertEqual(mounted.view.intrinsicContentSize.height, 100, accuracy: 0.5)
        func scrolls(_ view: UIView) -> [UIScrollView] {
            (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
        }
        let scroll = try XCTUnwrap(scrolls(mounted.view).first)
        let expected = ["first", "null", "missing", "tie", "last"]
        await wait { scroll.contentSize.width >= 1000 }
        for (position, id) in expected.enumerated() {
            scroll.setContentOffset(CGPoint(x: position * 200, y: 0), animated: false)
            await wait { visible.contains(id) && server.recorded.contains { $0.path == "/v/" + id } }
        }
        XCTAssertEqual(visible, expected)
        mounted.remount(); mounted.refresh()
        for position in expected.indices.reversed() {
            scroll.setContentOffset(CGPoint(x: position * 200, y: 0), animated: false)
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        for event in loaded where expected.contains(event.content.contentId) {
            sdk.sendContentEngagement(engagement: ContentVisibleImpressionEngagement(content: event.content, campaign: event.campaign))
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(visible, expected)
        XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 1)
        for id in expected {
            XCTAssertEqual(impressions[id], 1, id)
            XCTAssertEqual(server.recorded.filter { $0.path == "/v/" + id }.count, 1, id)
            XCTAssertEqual(server.recorded.filter { $0.path == "/i/" + id }.count, 1, id)
        }
    }

    func testEveryPlacementTreatsNumberedOnlyCampaignAsEmpty() async throws {
        for placement in Placement.allCases {
            let fixture = TemporarySDKFixture(); var impressions = 0
            let sdk = fixture.initialize { event in
                if event is ContentImpressionEvent || event is ContentVisibleImpressionEvent { impressions += 1 }
            }
            sdk.setUser(userId: "empty-user", sessionId: "empty-session")
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            server.reset(content: answer([content("one", step: 1, height: 310), content("zero", step: 0, height: 320)], base: server.url))
            let mounted = mount(placement); defer { mounted.close(); withExtendedLifetime(fixture) {} }
            await wait { server.recorded.contains { $0.path == "/choose" } }
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(impressions, 0, "\(placement)")
            XCTAssertEqual(mounted.fittingHeight?() ?? mounted.view.intrinsicContentSize.height, 0, accuracy: 0.5, "\(placement)")
        }
    }

    func testSinglePlacementsSkipPlaceholderRootsAcrossPayloads() async throws {
        for placement in [Placement.uikit, .swiftui] {
            let fixture = TemporarySDKFixture(); var visible: [String] = [], loads = 0
            let sdk = fixture.initialize { event in
                if let event = event as? ContentVisibleImpressionEvent { visible.append(event.content.contentId) }
                if event is ContentLoadEvent { loads += 1 }
            }
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            var addressed = content("addressed", height: 300); addressed["placeholderId"] = "p"
            var emptyAddress = content("empty-address", height: 300); emptyAddress["placeholderId"] = ""
            var root = content("root"); root["placeholderId"] = NSNull()
            var campaigns = answer([addressed, emptyAddress, content("step", step: 0)], base: server.url)
            let later = answer([root, content("later", height: 200)], base: server.url)
            campaigns[0]["payload"] = (campaigns[0]["payload"] as! [[String: Any]]) + (later[0]["payload"] as! [[String: Any]])
            server.reset(content: campaigns)
            let mounted = mount(placement); defer { mounted.close(); withExtendedLifetime(fixture) {} }
            await wait { visible == ["root"] && loads == 5 }
            XCTAssertEqual(mounted.fittingHeight?() ?? mounted.view.intrinsicContentSize.height, 100, accuracy: 0.5)
            mounted.remount(); mounted.refresh()
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertEqual(visible, ["root"])
            XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 1)
            XCTAssertFalse(server.recorded.contains { $0.path == "/i/addressed" || $0.path == "/v/addressed" })
        }
    }

    func testSinglePlacementsWithOnlyPlaceholderRootsStayEmpty() async throws {
        try await assertSinglePlaceholderFailure(invalidRoot: false)
    }

    func testSinglePlacementsRejectInvalidUnaddressedRootWithoutFallingThrough() async throws {
        try await assertSinglePlaceholderFailure(invalidRoot: true)
    }

    private func assertSinglePlaceholderFailure(invalidRoot: Bool) async throws {
        for placement in [Placement.uikit, .swiftui] {
            let fixture = TemporarySDKFixture(); var loads = 0, impressions = 0
            let sdk = fixture.initialize { event in
                if event is ContentLoadEvent { loads += 1 }
                if event is ContentImpressionEvent || event is ContentVisibleImpressionEvent { impressions += 1 }
            }
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            var addressed = content("addressed"); addressed["placeholderId"] = "p"
            var cards = [addressed]
            if invalidRoot {
                var invalid = content("invalid"); invalid["products"] = ["strategyId": "s", "fallback": false, "slots": []]
                cards += [invalid, content("later")]
            }
            server.reset(content: answer(cards, base: server.url))
            let mounted = mount(placement); defer { mounted.close(); withExtendedLifetime(fixture) {} }
            await wait { loads == cards.count }
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertEqual(impressions, 0, "\(placement)")
            XCTAssertEqual(mounted.fittingHeight?() ?? mounted.view.intrinsicContentSize.height, 0, accuracy: 0.5)
            XCTAssertFalse(server.recorded.contains { $0.path.hasPrefix("/i/") || $0.path.hasPrefix("/v/") })
        }
    }

    func testListKeepsPlaceholderRoots() async throws {
        let fixture = TemporarySDKFixture(); var visible: [String] = []
        let sdk = fixture.initialize { if let event = $0 as? ContentVisibleImpressionEvent { visible.append(event.content.contentId) } }
        let server = try RecordingServer(); try await server.start(); defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        var addressed = content("addressed"); addressed["placeholderId"] = "p"
        server.reset(content: answer([addressed, content("root")], base: server.url))
        let mounted = mount(.list); defer { mounted.close(); withExtendedLifetime(fixture) {} }
        await wait { visible == ["addressed"] }
        func scrolls(_ view: UIView) -> [UIScrollView] {
            (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
        }
        let scroll = try XCTUnwrap(scrolls(mounted.view).first)
        scroll.setContentOffset(CGPoint(x: 200, y: 0), animated: false)
        await wait { visible == ["addressed", "root"] }
    }

    func testListProductsKeepTheirContentAndCampaignAcrossScrollAndRemount() async throws {
        let fixture = TemporarySDKFixture()
        let builder = InlineRootProductBuilder()
        var products: [String: Int] = [:]
        let sdk = GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: { event in
            if let event = event as? ProductImpressionEvent {
                products[event.content.contentId, default: 0] += 1
                XCTAssertEqual(event.campaign.selector, "owner")
            }
        }, productViewBuilder: builder, productFilter: nil, uiSettings: nil,
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json")))
        fixture.initialize(sdk)
        let server = try RecordingServer(); try await server.start(); defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let cards = ["a", "b"].map { id -> [String: Any] in
            var card = content(id, height: 200)
            var variables = card["variables"] as! [String: Any]
            variables["elements"] = [["type": "products-container", "style": ["productContainerType": "grid", "gridSettings": ["columns": 1]]]]
            card["variables"] = variables
            card["products"] = ["strategyId": "s", "fallback": false, "slots": [["item": [:], "strId": 1, "slotId": "same", "fallback": false,
                "events": [["type": "visible_impression", "urls": [server.url + "/product/i/" + id]],
                           ["type": "click", "urls": [server.url + "/product/c/" + id]]]]]]
            return card
        }
        var campaigns = answer(cards, base: server.url); campaigns[0]["selector"] = "owner"
        server.reset(content: campaigns)
        let mounted = mount(.list); defer { mounted.close(); withExtendedLifetime(fixture) {} }
        await wait { products["a"] == 1 }
        func scrolls(_ view: UIView) -> [UIScrollView] {
            (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
        }
        let scroll = try XCTUnwrap(scrolls(mounted.view).first)
        scroll.setContentOffset(CGPoint(x: 200, y: 0), animated: false)
        await wait { products["b"] == 1 }
        mounted.remount(); mounted.refresh()
        scroll.setContentOffset(.zero, animated: false)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(products, ["a": 1, "b": 1])
        for id in ["a", "b"] {
            let button = try XCTUnwrap(builder.buttons[id])
            button.sendActions(for: .touchUpInside)
            await wait { server.recorded.contains { $0.path == "/product/c/" + id } }
            XCTAssertEqual(server.recorded.filter { $0.path == "/product/c/" + id }.count, 1)
            XCTAssertEqual(server.recorded.filter { $0.path == "/product/i/" + id }.count, 1)
        }
    }
}

private final class InlineRootProductBuilder: LegacyProductViewBuilder {
    var buttons: [String: UIButton] = [:]
    func createView(slot: Slot, content: CampaignContent, campaign: Campaign) -> UIView {
        let button = UIButton(type: .system)
        button.setTitle(content.contentId, for: .normal)
        button.addAction(UIAction { _ in
            XCTAssertEqual(campaign.selector, "owner")
            GravitySDK.instance.sendProductEngagement(engagement: ProductClickEngagement(slot: slot, content: content, campaign: campaign))
        }, for: .touchUpInside)
        buttons[content.contentId] = button
        return button
    }
}
