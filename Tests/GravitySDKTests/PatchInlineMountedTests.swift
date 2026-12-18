import XCTest
import SwiftUI
@testable import GravitySDK
@MainActor final class PatchInlineMountedTests: XCTestCase {
    func testIdenticalInitializeRetainsCompletedLoadAndImpression() async throws {
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        let sdk = fixture.initialize(proxyUrl: server.url)
        // Complete an anonymous request so initialize keeps the same effective user.
        server.setResponseHandler { _ in .init(json: ["user": ["uid": "device", "ses": "session"], "data": []]) }
        _ = await sdk.getContentBySelector(selector: "x", pageContext: PageContext(type: .other, data: [], location: ""))
        let state = InlineContentState<String>()
        state.appear()
        let load = try XCTUnwrap(state.begin())
        state.complete(load, value: "retained", height: 20)
        let opening = state.openingID
        XCTAssertTrue(state.markImpressed(openingID: opening))
        _ = fixture.initialize(proxyUrl: server.url)
        await Task.yield()
        state.disappear(); state.appear()
        XCTAssertNil(state.begin())
        XCTAssertEqual(state.value, "retained")
        XCTAssertEqual(state.openingID, opening)
        XCTAssertFalse(state.markImpressed(openingID: opening))
    }

    func testStaleProductVisibilityIsRejected() async throws {
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        var productEvents = 0
        let sdk = fixture.initialize(callback: { if $0 is ProductImpressionEvent { productEvents += 1 } }, proxyUrl: server.url)
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.setUser(userId: "old", sessionId: "s")
        server.setResponseHandler { _ in .init(json: ["data": [["payload": [["campaignId": "c", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [[
            "contentId": "old", "deliveryMethod": "inline", "contentType": "native", "templateSystemName": "inline-1",
            "variables": ["frameUI": ["container": ["style": ["size": ["height": 60]]]], "elements": [["type": "text", "text": "hello"]]]
        ]]]]]]]) }
        let response = await sdk.getContentBySelector(selector: "x", pageContext: PageContext(type: .other, data: [], location: ""), rules: nil, forInlinePlacement: true)
        let answer = try XCTUnwrap(response)
        let campaign = try XCTUnwrap(answer.data.first)
        let content = try XCTUnwrap(campaign.firstInlineRootContent())
        let slot = try JSONDecoder().decode(Slot.self, from: Data(#"{"slotId":"s","item":{},"fallback":false,"strId":1}"#.utf8))
        sdk.setUser(userId: "new", sessionId: "s")
        ProductEventService.instance.sendProductVisibleImpression(slot, content, campaign)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(productEvents, 0)
    }

    func testMountedRapidIdentity() async throws {
        let f = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        var events:[String] = []
        let sdk = f.initialize(callback:{ event in
            if let load = event as? ContentLoadEvent { events.append(load.content.contentId) }
        },proxyUrl:server.url)
        defer { server.stop(); withExtendedLifetime(f) {} }
        sdk.setUser(userId:"start",sessionId:"s")
        let page = PageContext(type:.other,data:[],location:"/page")
        let w = UIWindow(frame:UIScreen.main.bounds)
        let host = UIViewController()
        let v = GravityInlineView(selector:"x")
        v.initialize(pageContext:page)
        v.frame = CGRect(x:0,y:100,width:300,height:60)
        host.view.addSubview(v)
        server.setResponseHandler { request in
            if request.path != "/choose" { return .init(json:[:]) }
            let uid = (request.body["user"] as? [String:Any])?["custom"] as? String ?? "unknown"
            let data: [[String:Any]] = [["payload":[["campaignId":"B","variationId":"v","experienceId":"e","decisionId":"d","contents":[["contentId":uid,"deliveryMethod":"inline","contentType":"native","variables":["frameUI":["container":["style":["size":["height":60]]]],"elements":[["type":"text","text":"B"]]]]]]]]]
            return .init(json:["data":data])
        }
        w.rootViewController = host
        w.makeKeyAndVisible()
        defer { w.isHidden = true; w.rootViewController = nil }
        _ = await server.waitFor(1)
        try await Task.sleep(nanoseconds:300_000_000)
        XCTAssertEqual(events,["start"])
        sdk.setUser(userId:"middle",sessionId:"s")
        DispatchQueue.main.async { sdk.setUser(userId:"final",sessionId:"s") }
        try await Task.sleep(nanoseconds:700_000_000)
        let users = server.recorded.filter { $0.path == "/choose" }.compactMap { ($0.body["user"] as? [String:Any])?["custom"] as? String }
        XCTAssertEqual(users.filter{ $0 == "final" },["final"])
        XCTAssertEqual(events,["start","final"])
    }
}
