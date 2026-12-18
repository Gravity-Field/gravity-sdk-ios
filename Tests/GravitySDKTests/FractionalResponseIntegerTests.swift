import XCTest
@testable import GravitySDK

final class FractionalResponseIntegerTests: XCTestCase {
    func testContentStepsTruncateAndMalformedContentsKeepSiblings() throws {
        for (token, expected) in [("1.5", 1), ("-1.5", -1), ("0.9", 0), ("9223372036854775807", Int.max), ("-9223372036854775808", Int.min)] {
            let response = try decode(token)
            XCTAssertEqual(response.data.first?.payload.first?.contents.map(\.contentId), ["number", "sibling"], token)
            XCTAssertEqual(response.data.first?.payload.first?.contents.first?.step, expected, token)
        }
        for token in ["1e400", "1e100", "-1e100", "true", "\"1.5\"", "{}", "[]"] {
            let response = try decode(token)
            XCTAssertEqual(response.data.first?.payload.first?.contents.map(\.contentId), ["sibling"], token)
        }
    }

    func testProductCountsAndSlotIDsTruncateAndSkipOnlyMalformedSlot() throws {
        let fixture = TemporarySDKFixture(); _ = fixture.initialize()
        defer { withExtendedLifetime(fixture) {} }
        let data = Data(#"{"strategyId":"s","fallback":false,"pageNumber":1.9,"countPages":-2.9,"slots":[{"item":{},"fallback":false,"strId":1e100},{"item":{},"fallback":false,"strId":3.9}]}"#.utf8)
        let products = try JSONDecoder().decode(Products.self, from: data)
        XCTAssertEqual(products.pageNumber, 1)
        XCTAssertEqual(products.countPages, -2)
        XCTAssertEqual(products.slots?.map(\.strId), [3])
    }

    func testActionStepsTruncate() throws {
        let model = try JSONDecoder().decode(OnClickModel.self, from: Data(#"{"action":"open_step","step":-2.9}"#.utf8))
        XCTAssertEqual(model.step, -2)
    }

    @MainActor func testChooseWireKeepsFractionalContentAndValidSibling() async throws {
        let fixture = TemporarySDKFixture(); let sdk = fixture.initialize()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        server.setResponseHandler { _ in
            .init(json: [:], rawBody: Data(#"{"data":[{"payload":[{"campaignId":"c","experienceId":"e","variationId":"v","decisionId":"d","contents":[{"contentId":"fraction","contentType":"native","deliveryMethod":"inline","step":1.5},{"contentId":"root","contentType":"native","deliveryMethod":"inline"}]}]}]}"#.utf8))
        }
        let response = await sdk.getContentBySelector(selector: "fraction", pageContext: PageContext(type: .other, data: [], location: "/fraction"))
        XCTAssertEqual(response?.data.first?.payload.first?.contents.map(\.contentId), ["fraction", "root"])
        XCTAssertEqual(response?.data.first?.payload.first?.contents.first?.step, 1)
        XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 1)
    }

    private func decode(_ token: String) throws -> ContentResponse {
        let json = "{\"data\":[{\"payload\":[{\"campaignId\":\"c\",\"experienceId\":\"e\",\"variationId\":\"v\",\"decisionId\":\"d\",\"contents\":[{\"contentId\":\"number\",\"contentType\":\"native\",\"deliveryMethod\":\"inline\",\"step\":\(token)},{\"contentId\":\"sibling\",\"contentType\":\"native\",\"deliveryMethod\":\"inline\"}]}]}]}"
        return try JSONDecoder().decode(ContentResponse.self, from: Data(json.utf8))
    }
}
