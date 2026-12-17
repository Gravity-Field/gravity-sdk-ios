import XCTest
import UIKit
@testable import GravitySDK

@MainActor final class MalformedEventEntriesTests: XCTestCase {
    private func slot() -> [String: Any] {
        ["strId": 100, "item": ["sku": "kept"], "fallback": false]
    }
    private func content(_ id: String, endpoint: String = "http://127.0.0.1", delivery: String = "inline") -> [String: Any] {
        ["contentId": id, "deliveryMethod": delivery, "contentType": "native",
         "variables": ["onImpression": ["action": "impression"], "elements": [["type": "text", "text": "Kept"]]],
         "events": [["type": "impression", "urls": [endpoint + "/kept"]],
                    ["type": 42, "urls": ["SECRET"]],
                    ["type": "visible_impression", "urls": [endpoint + "/visible"]]]]
    }
    private func campaign(_ id: String, endpoint: String = "http://127.0.0.1", delivery: String = "inline") -> [String: Any] {
        ["selector": id, "payload": [["campaignId": id, "experienceId": "e", "variationId": "v", "decisionId": "d",
            "contents": [content(id, endpoint: endpoint, delivery: delivery),
                         ["contentId": "neighbour", "deliveryMethod": delivery, "contentType": "native"]]]]]
    }

    func testBadEntriesKeepContentSlotsAndOtherEventsWithStaticLocalWarnings() throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let logs = TestRequestRecorder<String>()
        let level = GravityLogger.logLevel
        GravityLogger.configure(.debug)
        sdk.logListener = { _, message in if message.contains("[Parsing]") { logs.append(message) } }
        defer { sdk.logListener = nil; GravityLogger.configure(level); withExtendedLifetime(fixture) {} }
        let bad: [Any] = [42, NSNull(), "SECRET", [:], ["type": 42, "urls": []],
                          ["type": "impression", "urls": "SECRET"], ["type": "impression", "urls": [42]],
                          ["type": "impression"], ["type": "impression", "urls": NSNull()]]
        for entry in bad {
            for index in 0..<3 {
                var events: [Any] = [["type": "impression", "urls": ["http://127.0.0.1/first"]],
                                     ["type": "future_action", "urls": []],
                                     ["type": "visible_impression", "urls": ["http://127.0.0.1/last"]]]
                events.insert(entry, at: index)
                var raw = content("kept"); raw["events"] = events
                do {
                let decoded = try JSONDecoder().decode(CampaignContent.self, from: JSONSerialization.data(withJSONObject: raw))
                XCTAssertEqual(decoded.contentId, "kept")
                XCTAssertEqual(decoded.events?.map(\.type), [.impression, .unknown("future_action"), .visibleImpression])
                XCTAssertEqual(decoded.events?.first?.urls, ["http://127.0.0.1/first"])
                var slot = slot(); slot["events"] = events
                let product = try JSONDecoder().decode(Slot.self, from: JSONSerialization.data(withJSONObject: slot))
                XCTAssertEqual(product.strId, 100)
                XCTAssertEqual(product.events?.map(\.type), [.unknown("impression"), .unknown("future_action"), .visibleImpression])
                XCTAssertEqual(product.events?.last?.urls, ["http://127.0.0.1/last"])
                } catch { XCTFail("Malformed event rejected its owner: \(error)") }
            }
        }
        XCTAssertEqual(logs.values.count, bad.count * 3 * 2)
        XCTAssertTrue(logs.values.allSatisfy { $0.contains("Warning: skipped malformed") })
        XCTAssertFalse(logs.values.joined().contains("SECRET"))
    }

    func testMissingNullAndWrongArrayShapesKeepExistingRules() throws {
        for value: Any? in [nil, NSNull()] {
            var raw = content("kept"); raw["events"] = value
            XCTAssertNil(try JSONDecoder().decode(CampaignContent.self, from: JSONSerialization.data(withJSONObject: raw)).events)
            var slot = slot(); slot["events"] = value
            XCTAssertNil(try JSONDecoder().decode(Slot.self, from: JSONSerialization.data(withJSONObject: slot)).events)
        }
        for value: Any in [42, "SECRET", ["type": "impression"]] {
            var raw = content("kept"); raw["events"] = value
            XCTAssertThrowsError(try JSONDecoder().decode(CampaignContent.self, from: JSONSerialization.data(withJSONObject: raw)))
            var slot = slot(); slot["events"] = value
            XCTAssertThrowsError(try JSONDecoder().decode(Slot.self, from: JSONSerialization.data(withJSONObject: slot)))
        }
    }

    func testBatchDirectGroupNoShowAndAnchorKeepContentsAndUsableEvents() async throws {
        let fixture = TemporarySDKFixture()
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let prepared = TestRequestRecorder<String>()
        let sdk = GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil,
            inAppPreparation: InAppPreparation { content, _ in prepared.append(content.contentId); return nil },
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json")), repository: repo)
        fixture.initialize(sdk)
        sdk.setUser(userId: "local", sessionId: "session")
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { [self] request in
            if request.path == "/visit" || request.path == "/event" { return .init(json: ["campaigns": [["campaignId": "headless"]]]) }
            if request.path != "/choose" { return .init(json: [:]) }
            let items = request.body["data"] as? [[String: Any]] ?? []
            return .init(json: ["data": items.map {
                campaign($0["selector"] as? String ?? $0["campaignId"] as? String ?? "group",
                         endpoint: server.url, delivery: "modal")
            }])
        }
        let page = PageContext(type: .other, data: [], location: "/events")
        async let a = sdk.getContentBySelector(selector: "a", pageContext: page)
        async let b = sdk.getContentBySelector(selector: "b", pageContext: page)
        try await awaitChooseWaiters(repo, 2); clock.advance(10)
        let pair = await (a, b)
        for response in [pair.0, pair.1] { assertKept(response) }
        let direct = await sdk.getContentBySelectorWithDetails(selector: "direct", pageContext: page)
        assertKept(direct?.data)
        let group = await sdk.getContentByGroupSelector(groupSelector: "group", pageContext: page)
        assertKept(group)
        for event in [false, true] {
            let result = event ? try await sdk.triggerEventNoShow(events: [], pageContext: page) : try await sdk.trackViewNoShow(pageContext: page)
            assertKept(result?.data)
        }
        if let campaign = direct?.data.data.first, let content = campaign.payload.first?.contents.first {
            ContentEventService.instance.sendContentImpression(content, campaign)
            _ = await server.waitFor(server.recorded.count + 1, timeout: 2)
            XCTAssertEqual(server.recorded.filter { $0.path == "/kept" }.count, 1)
        }
        let host = UIViewController(); let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let anchor = Task { await sdk.fetchAnchorContent(selector: "anchor", pageContext: page, viewController: host) }
        try await awaitChooseWaiters(repo, 1); clock.advance(10); await anchor.value
        XCTAssertEqual(prepared.values, ["anchor"])
    }

    private func assertKept(_ response: ContentResponse?, file: StaticString = #filePath, line: UInt = #line) {
        let contents = response?.data.first?.payload.first?.contents
        XCTAssertEqual(contents?.count, 2, file: file, line: line)
        XCTAssertEqual(contents?.last?.contentId, "neighbour", file: file, line: line)
        XCTAssertEqual(contents?.first?.events?.map(\.type), [.impression, .visibleImpression], file: file, line: line)
    }
}
