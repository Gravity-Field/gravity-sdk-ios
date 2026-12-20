import XCTest
import UIKit
@testable import GravitySDK

final class ContentClickEngagementTests: XCTestCase {
    @MainActor func testExplicitClickSendsOnlyTheFirstClickEventWithoutHostCallback() async throws {
        let fixture = TemporarySDKFixture()
        var callbacks = 0
        let sdk = fixture.initialize(callback: { _ in callbacks += 1 })
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let content = try content(events: [
            ["type": "foreign", "urls": [server.url + "/foreign"]],
            ["type": "click", "urls": [server.url + "/click-1", server.url + "/click-2"]],
            ["type": "click", "urls": [server.url + "/duplicate"]],
        ])

        sdk.sendContentEngagement(engagement: ContentClickEngagement(content: content, campaign: Campaign()))

        let requests = await server.waitFor(2)
        XCTAssertEqual(requests.map(\.path).sorted(), ["/click-1", "/click-2"])
        await expectNoRequest(server, after: 2)
        XCTAssertEqual(callbacks, 0)
    }

    @MainActor func testMissingClickEventAndClickButtonSendNothing() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let other = try content(events: [["type": "foreign", "urls": [server.url + "/foreign"]]])
        let click = try content(events: [["type": "click", "urls": [server.url + "/click"]]])

        sdk.sendContentEngagement(engagement: ContentClickEngagement(content: other, campaign: Campaign()))
        sdk.onClickHandler(onClickModel: OnClickModel(action: .unknown("click")), content: click,
            campaign: Campaign(), viewController: UIViewController())

        await expectNoRequest(server, after: 0)
    }

    private func content(events: [[String: Any]]) throws -> CampaignContent {
        let json: [String: Any] = ["contentId": "content", "contentType": "native", "deliveryMethod": "json",
                                   "events": events]
        return try JSONDecoder().decode(CampaignContent.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @MainActor private func expectNoRequest(_ server: RecordingServer, after count: Int) async {
        let extra = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in server.recorded.count > count }, object: nil)
        extra.isInverted = true
        await fulfillment(of: [extra], timeout: 0.3)
        XCTAssertEqual(server.recorded.count, count)
    }
}
