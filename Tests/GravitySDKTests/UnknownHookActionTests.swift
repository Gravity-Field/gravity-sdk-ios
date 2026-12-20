import XCTest
@testable import GravitySDK

final class UnknownHookActionTests: XCTestCase {
    @MainActor func testHooksWithUnknownActionSendNothing() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let service = ContentEventService.instance
        let campaign = Campaign()
        let unknown = content(hook: .unknown("click"), server: server)

        service.sendContentLoaded(unknown, campaign)
        service.sendContentImpression(unknown, campaign)
        service.sendContentVisibleImpression(unknown, campaign)
        service.sendContentClosed(unknown, campaign)
        _ = service.sendModalVisibleImpression(unknown, campaign, sdk: sdk, openingId: UUID(), scope: sdk.impressionScope)

        let extra = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in !server.recorded.isEmpty }, object: nil)
        extra.isInverted = true
        await fulfillment(of: [extra], timeout: 0.3)
        XCTAssertEqual(server.recorded.map(\.path), [])

        // The same hooks with a known action still send, so the silence above is not a broken setup.
        let known = content(hook: .load, server: server)
        service.sendContentLoaded(known, campaign)
        service.sendContentImpression(known, campaign)
        service.sendContentClosed(known, campaign)
        let sent = await server.waitFor(3)
        XCTAssertEqual(sent.map(\.path), ["/load", "/load", "/load"])
    }

    private func content(hook: Action, server: RecordingServer) -> CampaignContent {
        let action = ContentActionModel(action: hook)
        return CampaignContent(contentId: "hook", deliveryMethod: .inline, contentType: "test", step: nil,
            variables: Variables(onLoad: action, onImpression: action, onVisibleImpression: action, onClose: action),
            events: [Event(type: .unknown("click"), urls: [server.url + "/click"]),
                     Event(type: .load, urls: [server.url + "/load"])])
    }
}
