import XCTest
@testable import GravitySDK

final class ChooseBatchParityTests: XCTestCase {
    private let page = PageContext(type: .other, data: [], location: "/batch-parity")
    private func rules(_ value: String) -> [RtRule] {
        [RtRule(type: "filter", conditions: [RtRuleCondition(field: "sku", arguments: [RtRuleArgument(action: "in", value: [value])])])]
    }
    private func campaign(_ selector: String, _ id: String) -> [String: Any] {
        ["selector": selector, "payload": [["campaignId": "c", "experienceId": "e", "variationId": "v", "decisionId": "d",
            "contents": [["contentId": id, "contentType": "native", "deliveryMethod": "inline"]]]]]
    }
    private func contentId(_ response: ContentResponse?) -> String? { response?.data.first?.payload.first?.contents.first?.contentId }

    func testIdenticalRulesDedupButDifferentRulesForTheSameSelectorKeepTheirOwnResponses() async throws {
        let fixture = TemporarySDKFixture()
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let sdk = fixture.initialize(repository: repo)
        sdk.setUser(userId: "batch-user", sessionId: "session")
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { request in
            let item = (request.body["data"] as? [[String: Any]])?.first ?? [:]
            let rule = (item["rules"] as? [[String: Any]])?.first
            let condition = (rule?["conditions"] as? [[String: Any]])?.first
            let argument = (condition?["arguments"] as? [[String: Any]])?.first
            let value = (argument?["value"] as? [String])?.first ?? "missing"
            return .init(json: ["data": [self.campaign("same", value)]])
        }
        async let first = sdk.getContentBySelector(selector: "same", pageContext: page, rules: rules("A"))
        async let duplicate = sdk.getContentBySelector(selector: "same", pageContext: page, rules: rules("A"))
        async let different = sdk.getContentBySelector(selector: "same", pageContext: page, rules: rules("B"))
        try await awaitChooseWaiters(repo, 3)
        clock.advance(10)
        let (a, aa, b) = await (first, duplicate, different)
        XCTAssertEqual(contentId(a), "A")
        XCTAssertEqual(contentId(aa), "A")
        XCTAssertEqual(contentId(b), "B")
        let posts = server.recorded.filter { $0.path == "/choose" }
        XCTAssertEqual(posts.count, 2, "Identical rules share one request; different rules need independent same-identifier waves")
        XCTAssertTrue(posts.allSatisfy { ($0.body["data"] as? [Any])?.count == 1 && $0.body["rules"] == nil })
    }

    func testOneBatchCarriesEachCallsRulesInFlutterItemShape() async throws {
        let fixture = TemporarySDKFixture()
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let sdk = fixture.initialize(repository: repo)
        sdk.setUser(userId: "batch-user", sessionId: "session")
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        async let hero = sdk.getContentBySelector(selector: "hero", pageContext: page, rules: rules("A"))
        async let footer = sdk.getContentBySelector(selector: "footer", pageContext: page, rules: rules("B"))
        try await awaitChooseWaiters(repo, 2)
        clock.advance(10)
        _ = await (hero, footer)
        let posts = server.recorded.filter { $0.path == "/choose" }
        XCTAssertEqual(posts.count, 1)
        let body = try XCTUnwrap(posts.first?.body)
        XCTAssertNil(body["rules"])
        let items = try XCTUnwrap(body["data"] as? [[String: Any]])
        XCTAssertEqual(items.count, 2)
        for (selector, value) in [("hero", "A"), ("footer", "B")] {
            let item = try XCTUnwrap(items.first { $0["selector"] as? String == selector })
            let expected: [String: Any] = ["selector": selector, "option": ["skusOnly": false, "fields": NSNull()],
                "rules": [["id": NSNull(), "slots": NSNull(), "type": "filter", "conditions": [["field": "sku",
                    "arguments": [["action": "in", "value": [value]]]]]]]]
            XCTAssertEqual(item as NSDictionary, expected as NSDictionary)
        }
        let context = try XCTUnwrap(body["ctx"] as? [String: Any])
        for key in ["lng", "pageNumber", "referrer", "utm"] { XCTAssertTrue(context[key] is NSNull, key) }
        XCTAssertEqual(context["location"] as? String, "/batch-parity")
    }

    func testMalformedCampaignDoesNotDiscardAnotherRequestsValidAnswer() async throws {
        let fixture = TemporarySDKFixture()
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let sdk = fixture.initialize(repository: repo)
        sdk.setUser(userId: "batch-user", sessionId: "session")
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in .init(json: ["data": [42, ["selector": "bad", "payload": "malformed"], self.campaign("good", "valid")]]) }
        async let bad = sdk.getContentBySelector(selector: "bad", pageContext: page)
        async let good = sdk.getContentBySelector(selector: "good", pageContext: page)
        try await awaitChooseWaiters(repo, 2)
        clock.advance(10)
        let (badResponse, goodResponse) = await (bad, good)
        XCTAssertEqual(try XCTUnwrap(badResponse).data.count, 0)
        XCTAssertEqual(contentId(goodResponse), "valid")
        XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 1)
    }
}
