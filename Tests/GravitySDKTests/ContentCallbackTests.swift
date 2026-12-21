import XCTest
import UIKit
@testable import GravitySDK

@MainActor final class ContentCallbackTests: XCTestCase {
    private let page = PageContext(type: .other, data: [], location: "/content-callback")

    private func content(_ id: String) -> [String: Any] {
        ["data": [["payload": [["campaignId": id, "experienceId": "e", "variationId": "v", "decisionId": "d",
            "contents": [["contentId": id, "contentType": "native", "deliveryMethod": "modal",
                          "variables": ["elements": [["type": "text", "text": id]]]]]]]]], "extra": "kept"]
    }

    func testEveryHeadlessMethodPassesTheReturnedResponseOnTheMainThread() async throws {
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        var received: [GravityDataResponse<ContentResponse>] = []
        let sdk = fixture.initialize(GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
            gravityContentCallback: { XCTAssertTrue(Thread.isMainThread); received.append($0) },
            productViewBuilder: nil, productFilter: nil, uiSettings: nil,
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("queue.json"))))
        sdk.proxyUrl = server.url
        var campaigns: [[String: Any]] = [["campaignId": "c", "delayTime": 700]]
        server.setResponseHandler { [content] request in .init(json: request.path == "/choose" ? content("c") : ["campaigns": campaigns]) }

        let calls: [(String, () async throws -> GravityDataResponse<ContentResponse>?)] = [
            ("view", { try await sdk.trackViewNoShow(pageContext: self.page) }),
            ("event", { try await sdk.triggerEventNoShow(events: [], pageContext: self.page) }),
            ("selector", { await sdk.getContentBySelectorWithDetails(selector: "s", pageContext: self.page) }),
            ("campaign", { await sdk.getContentByCampaignIdWithDetails("c", self.page) })
        ]
        for (name, call) in calls {
            received = []
            let returned = try await call()
            XCTAssertNotNil(returned, name)
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(received.count, 1, name)
            XCTAssertEqual(received.first?.json, returned?.json, name)
            XCTAssertEqual(received.first?.json["extra"]?.stringValue, "kept", name)
            XCTAssertEqual(received.first?.delayTime, returned?.delayTime, name)
            XCTAssertEqual(received.first?.data.data.first?.payload.first?.contents.first?.contentId, "c", name)
        }

        received = []
        campaigns = []
        let nothing = try await sdk.trackViewNoShow(pageContext: page)
        XCTAssertNil(nothing)
        _ = await sdk.getContentBySelector(selector: "s", pageContext: page)
        _ = await sdk.getContentByCampaignId("c", page)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(received.count, 0, "no campaign, or a method that does not return raw JSON")
    }

    /// Every call shape of the earlier overloads still compiles and picks one overload.
    private func compileFixture(events: @escaping GravityEventCallback, contents: @escaping GravityContentCallback, preparation: InAppPreparation) {
        GravitySDK.initialize(apiKey: "", section: "")
        GravitySDK.initialize(apiKey: "", section: "") { _ in }
        GravitySDK.initialize(apiKey: "", section: "") { event in _ = event }
        GravitySDK.initialize(apiKey: "", section: "", gravityEventCallback: nil)
        GravitySDK.initialize(apiKey: "", section: "", gravityEventCallback: { _ in }, productFilter: { _ in true })
        GravitySDK.initialize(apiKey: "", section: "", gravityEventCallback: { _ in }) { _ in true }
        GravitySDK.initialize(apiKey: "", section: "", logLevel: .none, inAppPreparation: preparation)
        GravitySDK.initialize(apiKey: "", section: "", gravityEventCallback: events, inAppPreparation: nil)
        GravitySDK.initialize(apiKey: "", section: "", gravityContentCallback: contents)
        GravitySDK.initialize(apiKey: "", section: "", gravityEventCallback: { _ in }, gravityContentCallback: { _ in }, inAppPreparation: preparation)
    }
}
