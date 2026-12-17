import XCTest
import SwiftUI
@testable import GravitySDK

@MainActor final class GridNullSlotImpressionTests: ProductsGridTestCase {
    func testTwoNullSlotsTrackOnceAcrossScrollRemountAndViewRecreation() async throws {
        let fixture = TemporarySDKFixture()
        let builder = GridTestBuilder()
        let counted = TestRequestRecorder<String>()
        let sdk = GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: { event in
            if let product = event as? ProductImpressionEvent { counted.append(product.content.contentId + ":" + String(product.slot.strId)) }
        }, productViewBuilder: builder, productFilter: nil, uiSettings: nil,
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json")))
        fixture.initialize(sdk)
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        let slots = try (0..<2).map { index in
            try JSONDecoder().decode(Slot.self, from: JSONSerialization.data(withJSONObject: [
                "strId": index, "slotId": NSNull(), "item": [:], "fallback": false,
                "events": [["type": "visible_impression", "urls": [server.url + "/product/" + String(index)]]]
            ]))
        }
        let content = makeContent(slots: slots, style: Style(productContainerType: .grid), contentId: "first")
        let host = UIHostingController(rootView: NullSlotGridHost(content: content))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 360, height: 700))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        settle(host)
        await waitForLayout { counted.values.count == 2 }
        XCTAssertEqual(Set(counted.values), ["first:0", "first:1"])
        guard counted.values.count == 2 else { return }
        let scroll = try XCTUnwrap(scrollViews(in: host.view).first)
        scroll.setContentOffset(CGPoint(x: 0, y: 900), animated: false); settle(host)
        scroll.setContentOffset(.zero, animated: false); settle(host)
        window.rootViewController = nil; window.rootViewController = host; settle(host)
        host.rootView = NullSlotGridHost(content: content); settle(host)
        XCTAssertEqual(counted.values.count, 2)
        let firstWire = await server.waitFor(2, timeout: 2)
        XCTAssertEqual(firstWire.count, 2)
        host.rootView = NullSlotGridHost(content: makeContent(slots: slots, style: Style(productContainerType: .grid), contentId: "second"))
        settle(host)
        await waitForLayout { counted.values.count == 4 }
        XCTAssertEqual(Set(counted.values), ["first:0", "first:1", "second:0", "second:1"])
        let secondWire = await server.waitFor(4, timeout: 2)
        XCTAssertEqual(secondWire.filter { $0.path == "/product/0" }.count, 2)
        XCTAssertEqual(secondWire.filter { $0.path == "/product/1" }.count, 2)
    }
}

private struct NullSlotGridHost: View {
    let content: CampaignContent
    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                GravityElements(content: content, campaign: Campaign(), onClickCallback: { _ in })
                Color.clear.frame(height: 1600)
            }
        }
    }
}
