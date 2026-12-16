import XCTest
import SwiftUI
@testable import GravitySDK

@MainActor final class MalformedProductSlotsTests: ProductsGridTestCase {
    func testBadSlotsAreSkippedWithStaticWarningsAndKeepTheirOwnTracking() throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let logs = TestRequestRecorder<String>()
        let level = GravityLogger.logLevel
        GravityLogger.configure(.debug)
        sdk.logListener = { _, message in if message.contains("[Parsing]") { logs.append(message) } }
        defer { sdk.logListener = nil; GravityLogger.configure(level); withExtendedLifetime(fixture) {} }
        let badSlots: [Any] = [42, NSNull(), "SECRET", ["item": ["secret": "SECRET"], "fallback": false],
            ["strId": 99, "fallback": false], ["strId": 99, "item": [:]],
            ["strId": "99", "item": [:], "fallback": false],
            ["strId": 99, "item": [], "fallback": false]]
        for index in 0..<3 {
            for bad in badSlots {
                XCTAssertThrowsError(try JSONDecoder().decode(Slot.self, from: JSONSerialization.data(withJSONObject: bad, options: .fragmentsAllowed)))
                var slots: [Any] = (0..<3).map { ProductSlotFixtures.slot($0) }
                slots[index] = bad
                do {
                    let products = try ProductSlotFixtures.decode(slots)
                    let ids = (0..<3).filter { $0 != index }
                    XCTAssertEqual(products.slots?.map(\.strId), ids.map { 100 + $0 })
                    XCTAssertEqual(products.slots?.map(\.slotId), ids.map { "slot-\($0)" })
                    for (slot, original) in zip(products.slots ?? [], ids) {
                        XCTAssertEqual(slot.item["sku"] as? String, "sku-\(original)")
                        XCTAssertEqual(slot.events?.first?.urls, ["http://127.0.0.1/slot/\(original)/impression"])
                        XCTAssertEqual(slot.events?.last?.urls, ["http://127.0.0.1/slot/\(original)/click"])
                    }
                } catch { XCTFail("One bad slot rejected valid products: \(error)") }
            }
        }
        XCTAssertEqual(logs.values.count, 3 * badSlots.count)
        XCTAssertTrue(logs.values.allSatisfy { $0.contains("Warning:") })
        XCTAssertFalse(logs.values.joined().contains("SECRET"))
    }

    func testWrongSlotsShapeAndRequiredProductFieldsRemainStrict() throws {
        for slots: Any in [42, "SECRET", true, ["bad": "object"]] {
            XCTAssertThrowsError(try ProductSlotFixtures.decode(slots))
        }
        for key in ["strategyId", "fallback"] {
            var products = ProductSlotFixtures.products([])
            products.removeValue(forKey: key)
            XCTAssertThrowsError(try JSONDecoder().decode(Products.self, from: JSONSerialization.data(withJSONObject: products)))
        }
        for patch: [String: Any] in [["strategyId": 42], ["fallback": "false"], ["name": 42], ["pageNumber": "bad"], ["countPages": false]] {
            var products = ProductSlotFixtures.products([])
            products.merge(patch) { _, new in new }
            XCTAssertThrowsError(try JSONDecoder().decode(Products.self, from: JSONSerialization.data(withJSONObject: products)))
        }
        for slots: Any? in [nil, NSNull()] {
            var products = ProductSlotFixtures.products([])
            products["slots"] = slots
            XCTAssertNil(try JSONDecoder().decode(Products.self, from: JSONSerialization.data(withJSONObject: products)).slots)
        }
    }

    func testMergedChooseAndDirectChooseKeepProductsAndTheirNeighbour() async throws {
        let fixture = TemporarySDKFixture()
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let sdk = fixture.initialize(repository: repo)
        sdk.setUser(userId: "local", sessionId: "session")
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { request in
            let items = request.body["data"] as? [[String: Any]] ?? []
            return .init(json: ["data": items.map { item -> [String: Any] in
                let selector = item["selector"] as? String ?? "invalid"
                var slots: [Any] = (0..<3).map { ProductSlotFixtures.slot($0) }
                if selector == "damaged" { slots[1] = ["item": [:], "fallback": false] }
                return ProductSlotFixtures.campaign(selector, slots: slots)
            }])
        }
        let page = PageContext(type: .other, data: [], location: "/slots-batch")
        async let damaged = sdk.getContentBySelector(selector: "damaged", pageContext: page)
        async let neighbour = sdk.getContentBySelector(selector: "neighbour", pageContext: page)
        try await awaitChooseWaiters(repo, 2); clock.advance(10)
        let results = await (damaged, neighbour)
        XCTAssertEqual(results.0?.data.first?.payload.first?.contents.first?.products?.slots?.map(\.strId), [100, 102])
        XCTAssertEqual(results.1?.data.first?.payload.first?.contents.first?.products?.slots?.map(\.strId), [100, 101, 102])
        XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 1)
        let direct = await sdk.getContentBySelectorWithDetails(selector: "damaged", pageContext: page)
        XCTAssertEqual(direct?.data.data.first?.payload.first?.contents.first?.products?.slots?.map(\.strId), [100, 102])
    }

    func testBothNoShowAPIsAndAnchorFetchKeepValidSlots() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        sdk.setUser(userId: "local", sessionId: "session")
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let slots: [Any] = [false, ProductSlotFixtures.slot(1), ["item": [:], "fallback": false]]
        server.setResponseHandler { request in
            if request.path == "/visit" || request.path == "/event" { return .init(json: ["campaigns": [["campaignId": "products"]]]) }
            return .init(json: ["data": [ProductSlotFixtures.campaign("products", slots: slots, delivery: "modal")]])
        }
        let page = PageContext(type: .other, data: [], location: "/slots-headless")
        let visit = try await sdk.trackViewNoShow(pageContext: page)
        let event = try await sdk.triggerEventNoShow(events: [], pageContext: page)
        for response in [visit, event] {
            XCTAssertEqual(response?.data.data.first?.payload.first?.contents.first?.products?.slots?.map(\.strId), [101])
        }
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        await sdk.fetchAnchorContent(selector: "products", pageContext: page, viewController: host)
        let modal = host.presentedViewController as? InAppHostingController<GravityModalContent>
        XCTAssertEqual(modal?.rootView.content.products?.slots?.map(\.strId), [101])
    }

    func testInlineRowAndGridRenderAndTrackSurvivorsWithoutIndexShifts() async throws {
        for grid in [false, true] {
            for badIndex in 0..<3 {
                let fixture = TemporarySDKFixture()
                let builder = SlotTrackingBuilder()
                let impressions = TestRequestRecorder<Int>()
                let visible = expectation(description: "Both surviving products visible")
                visible.expectedFulfillmentCount = 2
                let sdk = GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: { event in
                    if let product = event as? ProductImpressionEvent, !impressions.values.contains(product.slot.strId) {
                        impressions.append(product.slot.strId); visible.fulfill()
                    }
                }, productViewBuilder: builder, productFilter: nil, uiSettings: nil,
                    visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("wrimp.json")))
                fixture.initialize(sdk)
                sdk.setUser(userId: "local", sessionId: "session")
                let server = try RecordingServer(); try await server.start()
                sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
                let endpoint = server.url
                var slots: [Any] = (0..<3).map { ProductSlotFixtures.slot($0, endpoint: endpoint) }
                slots[badIndex] = ["item": [:], "fallback": false]
                let answer = ProductSlotFixtures.campaign("products", slots: slots, grid: grid)
                server.setResponseHandler { request in .init(json: request.path == "/choose" ? ["data": [answer]] : [:]) }
                let host = UIViewController()
                let inline = GravityInlineView(selector: "products")
                inline.frame = CGRect(x: 0, y: 100, width: 320, height: 220)
                host.view.addSubview(inline)
                let window = UIWindow(frame: UIScreen.main.bounds)
                window.rootViewController = host; window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil; server.stop(); withExtendedLifetime(fixture) {} }
                inline.initialize(pageContext: .init(type: .other, data: [], location: "/slots-inline"))
                await fulfillment(of: [visible], timeout: 3)
                let survivors = (0..<3).filter { $0 != badIndex }
                XCTAssertEqual(Set(builder.buttons.keys), Set(survivors.map { 100 + $0 }))
                XCTAssertEqual(Set(impressions.values), Set(survivors.map { 100 + $0 }))
                if builder.buttons.isEmpty {
                    await sdk.offlineEventQueue.stop()
                    continue // Keep checking every bad-slot position after recording the failed expectations.
                }
                for index in survivors {
                    let button = try XCTUnwrap(builder.buttons[100 + index])
                    XCTAssertEqual(button.title(for: .normal), "sku-\(index)")
                    button.sendActions(for: .touchUpInside)
                }
                let expectedPaths = Set(survivors.flatMap { ["/slot/\($0)/impression", "/slot/\($0)/click"] })
                let sent = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                    expectedPaths.isSubset(of: Set(server.recorded.map(\.path)))
                }, object: nil)
                await fulfillment(of: [sent], timeout: 3)
                XCTAssertEqual(Set(server.recorded.filter { $0.path.hasPrefix("/slot/") }.map(\.path)), expectedPaths)
                await sdk.offlineEventQueue.stop()
            }
        }
    }

    func testAllBadSlotsBehaveLikeAnEmptyListWhenRendered() async throws {
        let fixture = TemporarySDKFixture()
        let builder = SlotTrackingBuilder()
        let impressions = TestRequestRecorder<Int>()
        let sdk = GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: { event in
            if let product = event as? ProductImpressionEvent { impressions.append(product.slot.strId) }
        }, productViewBuilder: builder, productFilter: nil, uiSettings: nil,
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("wrimp.json")))
        fixture.initialize(sdk)
        defer { withExtendedLifetime(fixture) {} }
        for grid in [false, true] {
            for slots: [Any] in [[], [false, ["item": [:], "fallback": false]]] {
                let data = try JSONSerialization.data(withJSONObject: ["data": [ProductSlotFixtures.campaign("empty", slots: slots, grid: grid)]])
                let response = try JSONDecoder().decode(ContentResponse.self, from: data)
                let campaign = try XCTUnwrap(response.data.first)
                let content = try XCTUnwrap(campaign.payload.first?.contents.first)
                XCTAssertEqual(content.products?.slots?.count, 0)
                let host = UIHostingController(rootView: GravityElements(content: content, campaign: campaign, onClickCallback: { _ in }))
                let window = UIWindow(frame: UIScreen.main.bounds)
                window.rootViewController = host; window.makeKeyAndVisible()
                settle(host)
                window.isHidden = true; window.rootViewController = nil
            }
        }
        XCTAssertTrue(builder.buttons.isEmpty)
        XCTAssertTrue(impressions.values.isEmpty)
        await sdk.offlineEventQueue.stop()
    }
}

private enum ProductSlotFixtures {
    static func slot(_ index: Int, endpoint: String = "http://127.0.0.1") -> [String: Any] {
        ["item": ["sku": "sku-\(index)"], "strId": 100 + index, "slotId": "slot-\(index)", "fallback": false,
         "events": [["type": "visible_impression", "urls": [endpoint + "/slot/\(index)/impression"]],
                    ["type": "click", "urls": [endpoint + "/slot/\(index)/click"]]]]
    }
    static func products(_ slots: Any) -> [String: Any] { ["strategyId": "strategy", "fallback": false, "slots": slots] }
    static func decode(_ slots: Any) throws -> Products {
        try JSONDecoder().decode(Products.self, from: JSONSerialization.data(withJSONObject: products(slots)))
    }
    static func campaign(_ selector: String, slots: [Any], delivery: String = "inline", grid: Bool = false) -> [String: Any] {
        ["selector": selector, "payload": [["campaignId": selector, "experienceId": "e", "variationId": "v", "decisionId": "d",
            "contents": [["contentId": selector, "deliveryMethod": delivery, "contentType": "native", "products": products(slots),
                "variables": ["frameUI": ["container": ["style": ["size": ["height": 220]]]],
                    "elements": [["type": "products-container", "style": ["productContainerType": grid ? "grid" : "row",
                        "size": ["width": 80, "height": 80], "gridSettings": ["columns": 2]]]]]]]]]]
    }
}

private final class SlotTrackingBuilder: LegacyProductViewBuilder {
    var buttons: [Int: UIButton] = [:]
    func createView(slot: Slot, content: CampaignContent, campaign: Campaign) -> UIView {
        let button = UIButton(type: .system)
        button.setTitle(slot.item["sku"] as? String, for: .normal)
        button.addAction(UIAction { _ in
            GravitySDK.instance.sendProductEngagement(engagement: ProductClickEngagement(slot: slot, content: content, campaign: campaign))
        }, for: .touchUpInside)
        button.widthAnchor.constraint(equalToConstant: 80).isActive = true
        button.heightAnchor.constraint(equalToConstant: 80).isActive = true
        buttons[slot.strId] = button
        return button
    }
}
