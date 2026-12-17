import XCTest
import UIKit
@testable import GravitySDK

@MainActor final class EngagementCallerRetryTests: XCTestCase {
    func testNativeProductAndHostEngagementCallersRetryWithoutBlockingMainThread() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        let attempts = TestRequestRecorder<String>()
        server.setResponseHandler { request in
            attempts.append(request.path)
            return .init(json: [:], status: attempts.values.filter { $0 == request.path }.count == 1 ? 503 : 200)
        }
        func content(_ prefix: String) -> CampaignContent {
            CampaignContent(contentId: prefix, deliveryMethod: .inline, contentType: "native", step: nil,
                variables: Variables(onLoad: ContentActionModel(action: .load), onImpression: ContentActionModel(action: .impression),
                                     onClose: ContentActionModel(action: .close)),
                events: [(Action.load, "load"), (.impression, "impression"), (.close, "close"), (.cancel, "click")].map {
                    Event(type: $0.0, urls: [server.url + "/" + prefix + $0.1])
                })
        }
        func slot(_ prefix: String) throws -> Slot {
            try JSONDecoder().decode(Slot.self, from: JSONSerialization.data(withJSONObject: [
                "strId": 1, "slotId": "slot", "item": [:], "fallback": false,
                "events": [["type": "click", "urls": [server.url + "/" + prefix + "product-click"]],
                           ["type": "visible_impression", "urls": [server.url + "/" + prefix + "product-visible"]]]
            ]))
        }
        let campaign = Campaign(), native = content("")
        ContentEventService.instance.sendContentLoaded(native, campaign)
        ContentEventService.instance.sendContentImpression(native, campaign)
        ContentEventService.instance.sendContentClosed(native, campaign)
        sdk.onClickHandler(onClickModel: OnClickModel(action: .cancel, closeOnClick: false),
            content: native, campaign: campaign, viewController: UIViewController())
        ProductEventService.instance.sendProductClick(try slot(""), native, campaign)
        ProductEventService.instance.sendProductVisibleImpression(try slot(""), native, campaign)
        let host = content("host-")
        sdk.sendContentEngagement(engagement: ContentImpressionEngagement(content: host, campaign: campaign))
        sdk.sendContentEngagement(engagement: ContentCloseEngagement(content: host, campaign: campaign))
        sdk.sendProductEngagement(engagement: ProductClickEngagement(slot: try slot("host-"), content: host, campaign: campaign))
        sdk.sendProductEngagement(engagement: ProductVisibleImpressionEngagement(slot: try slot("host-"), content: host, campaign: campaign))
        let mainThread = expectation(description: "UI can handle close while retry tasks are suspended")
        DispatchQueue.main.async { mainThread.fulfill() }
        await fulfillment(of: [mainThread], timeout: 0.5)
        let requests = await server.waitFor(20, timeout: 4)
        let paths = ["load", "impression", "close", "click", "product-click", "product-visible",
                     "host-impression", "host-close", "host-product-click", "host-product-visible"]
        for path in paths { XCTAssertEqual(requests.filter { $0.path == "/" + path }.count, 2, path) }
        XCTAssertEqual(requests.count, 20)
    }
}
