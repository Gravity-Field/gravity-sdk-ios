import XCTest
@testable import GravitySDK

final class MalformedContentTests: XCTestCase {
    func testNumericPlaceholderIdKeepsContent() throws {
        var numeric = content()
        numeric["contentId"] = "numeric"
        numeric["placeholderId"] = 7
        let response = try decode([["payload": [variation(contents: [numeric, content()])]]])
        let campaign = try XCTUnwrap(response.data.first)
        let contents = try XCTUnwrap(campaign.payload.first?.contents)
        XCTAssertEqual(contents.map(\.contentId), ["numeric", "good"])
        XCTAssertNil(contents.first?.placeholderId)
        XCTAssertEqual(campaign.firstInlineRootContent()?.contentId, "numeric")
    }

    func testMalformedObjectsDropOnlyTheirContent() throws {
        let malformed: [Any] = ["bad", 42, true, ["bad"]]
        for field in ["variables", "products", "frameUI", "style", "onClick", "events", "eventsField"] {
            for value in malformed {
                var bad: [String: Any] = ["contentId": "bad", "deliveryMethod": "modal", "contentType": "test"]
                switch field {
                case "frameUI": bad["variables"] = ["frameUI": value]
                case "style", "onClick": bad["variables"] = ["elements": [["type": "text", field: value]]]
                case "events": bad["events"] = [value]
                case "eventsField":
                    if value is [String] { continue }
                    bad["events"] = value
                default: bad[field] = value
                }
                let good: [String: Any] = ["contentId": "good", "deliveryMethod": "modal", "contentType": "test"]
                func campaign(_ contents: [Any]) -> [String: Any] {
                    ["payload": [["campaignId": "c", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": contents]]]
                }
                let json = try JSONSerialization.data(withJSONObject: ["data": [campaign([good, bad, NSNull(), "bad", 42, true, ["bad"], good]), campaign([good])]])
                do {
                    let response = try JSONDecoder().decode(ContentResponse.self, from: json)
                    XCTAssertEqual(response.data.count, 2)
                    // Bad event entries preserve their content; form style/actions keep their defaults.
                    let expected = ["style", "onClick", "events"].contains(field) ? ["good", "bad", "good"] : ["good", "good"]
                    XCTAssertEqual(response.data[0].payload[0].contents.map(\.contentId), expected, "\(field): \(value)")
                    XCTAssertEqual(response.data[1].payload[0].contents.map(\.contentId), ["good"])
                } catch { XCTFail("\(field): \(value) invalidated response: \(error)") }
            }
        }
    }
    func testAbsentAndNullOptionalObjectsRemainValid() throws {
        let json = Data(#"{"data":[{"payload":[{"campaignId":"c","experienceId":"e","variationId":"v","decisionId":"d","contents":[{"contentId":"absent","deliveryMethod":"modal","contentType":"test"},{"contentId":"null","deliveryMethod":"modal","contentType":"test","variables":null,"products":null,"events":null},{"contentId":"valid","deliveryMethod":"modal","contentType":"test","variables":{"frameUI":null,"elements":[{"type":"text","style":{},"onClick":null}],"custom-key":"preserved"},"events":[]}]}]}]}"#.utf8)
        let contents = try JSONDecoder().decode(ContentResponse.self, from: json).data[0].payload[0].contents
        XCTAssertEqual(contents.map(\.contentId), ["absent", "null", "valid"])
        XCTAssertEqual(contents[2].rawVariables["custom-key"], .string("preserved"))
    }

    private func content(items: Any? = nil) -> [String: Any] {
        var value: [String: Any] = ["contentId": "good", "deliveryMethod": "modal", "contentType": "test"]
        value["items"] = items
        return value
    }

    private func variation(contents: Any) -> [String: Any] {
        ["campaignId": "c", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": contents]
    }

    private func decode(_ data: [Any]) throws -> ContentResponse {
        try JSONDecoder().decode(ContentResponse.self, from: JSONSerialization.data(withJSONObject: ["data": data]))
    }

    func testMalformedItemsDropOnlyTheirOwnEntry() throws {
        let items: [Any] = ["bad", 42, true, NSNull(), ["id": 42], ["id": "bad", "values": ["key": 42]],
                            ["id": "good", "values": ["key": "kept"]]]
        let response = try decode([["payload": [variation(contents: [content(items: items), content()])]]])
        let contents = response.data[0].payload[0].contents
        XCTAssertEqual(contents.count, 2)
        XCTAssertEqual(contents.first?.items?.map(\.id), ["good"])
        XCTAssertEqual(contents.first?.items?.first?.values, ["key": "kept"])
    }

    func testNonListItemsBecomeEmptyWhileAbsentAndNullStayNil() throws {
        for invalid: Any in ["bad", 42, true, ["bad": "object"]] {
            let response = try decode([["payload": [variation(contents: [content(items: invalid), content(), content(items: NSNull())])]]])
            let contents = response.data[0].payload[0].contents
            guard contents.count == 3 else { XCTFail("Malformed items dropped their content"); continue }
            XCTAssertEqual(contents.first?.items?.count, 0)
            XCTAssertNil(contents[1].items)
            XCTAssertNil(contents[2].items)
        }
    }

    func testMalformedVariationsDropOnlyTheirOwnVariation() throws {
        let good = variation(contents: [content()])
        var missing = good
        missing.removeValue(forKey: "contents")
        var invalids = [missing]
        for invalid: Any in ["bad", 42, true, ["bad": "object"], NSNull()] {
            invalids.append(variation(contents: invalid))
            if !(invalid is String) {
                var badId = good; badId["campaignId"] = invalid; invalids.append(badId)
            }
        }
        var missingId = good; missingId.removeValue(forKey: "campaignId"); invalids.append(missingId)
        for invalid in invalids {
            let response = try decode([["payload": [good, invalid, good]], ["payload": [good]]])
            XCTAssertEqual(response.data.count, 2)
            XCTAssertEqual(response.data[0].payload.count, 2)
            XCTAssertEqual(response.data[1].payload.count, 1)
        }
    }

    func testMalformedCampaignsDropOnlyTheirOwnCampaign() throws {
        let good = ["payload": [variation(contents: [content()])]]
        for invalid: Any in ["bad", 42, true, NSNull(), [:], ["payload": "bad"], ["payload": 42],
                             ["payload": true], ["payload": NSNull()], ["payload": ["bad": "object"]]] {
            let response = try decode([good, invalid, good])
            XCTAssertEqual(response.data.count, 2)
            XCTAssertEqual(response.data.map { $0.payload.count }, [1, 1])
        }
    }

    func testCampaignWhoseVariationsWereAllDroppedStaysWithEmptyPayload() throws {
        var invalidId = variation(contents: [])
        invalidId["campaignId"] = false
        let response = try decode([
            ["selector": "emptied", "payload": [variation(contents: "bad"), invalidId]],
            ["selector": "already-empty", "payload": []],
            ["selector": "valid", "payload": [variation(contents: [content()])]]
        ])
        XCTAssertEqual(response.data.map(\.selector), ["emptied", "already-empty", "valid"])
        XCTAssertEqual(response.data.map { $0.payload.count }, [0, 0, 1])
        XCTAssertEqual(response.data.last?.payload.first?.contents.map(\.contentId), ["good"])
    }

    func testMalformedTrackingCampaignIdsPreserveValidCampaigns() throws {
        for invalid: Any in ["bad", 42, true, NSNull(), [:], ["campaignId": 42], ["campaignId": true],
                             ["campaignId": NSNull()], ["campaignId": "bad", "trigger": 42], ["campaignId": "bad", "trigger": true], ["campaignId": "bad", "trigger": [:]], ["campaignId": ["bad"]], ["campaignId": ["bad": "object"]]] {
            let data = try JSONSerialization.data(withJSONObject: ["campaigns": [["campaignId": "before"], invalid, ["campaignId": "after"]]])
            let response = try JSONDecoder().decode(CampaignIdsResponse.self, from: data)
            XCTAssertEqual(response.campaigns.map(\.campaignId), ["before", "after"])
        }
    }

    @MainActor func testOneLocalWarningForEachDroppedUnit() throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let previousLevel = GravityLogger.logLevel
        let previousListener = sdk.logListener
        let logs = TestRequestRecorder<String>()
        GravityLogger.configure(.debug)
        sdk.logListener = { _, message in
            if message.contains("[Parsing]") { logs.append(message) }
        }
        defer { sdk.logListener = previousListener; GravityLogger.configure(previousLevel); withExtendedLifetime(fixture) {} }
        let good = variation(contents: [content()])
        let badContent: [String: Any] = ["contentId": "bad", "deliveryMethod": "modal", "contentType": "test", "variables": "SECRET"]
        let withItems = content(items: ["SECRET", NSNull(), ["id": "good"]])
        let mixed = variation(contents: [badContent, withItems, content()])
        let response: ContentResponse
        do { response = try decode([["payload": "SECRET"], ["payload": [variation(contents: "SECRET"), mixed, good]]]) }
        catch { XCTFail("Malformed unit invalidated response: \(error)"); return }
        XCTAssertEqual(response.data.count, 1)
        XCTAssertEqual(response.data[0].payload.count, 2)
        XCTAssertEqual(response.data[0].payload[0].contents.count, 2)
        XCTAssertEqual(logs.values.count, 5)
        XCTAssertTrue(logs.values.allSatisfy { $0.contains("Warning:") })
        XCTAssertFalse(logs.values.joined().contains("SECRET"))
    }

    func testInvalidJSONAndWrongTopLevelShapesStillFail() {
        for json in ["not json", "[]", "42", "null", "{\"data\":{}}", "{\"data\":true}"] {
            XCTAssertThrowsError(try JSONDecoder().decode(ContentResponse.self, from: Data(json.utf8)))
            XCTAssertThrowsError(try ChooseBatchRequest.parseResponse(Data(json.utf8)))
        }
        for json in ["not json", "[]", "42", "null", "{\"campaigns\":{}}"] {
            XCTAssertThrowsError(try JSONDecoder().decode(CampaignIdsResponse.self, from: Data(json.utf8)))
        }
    }

}
