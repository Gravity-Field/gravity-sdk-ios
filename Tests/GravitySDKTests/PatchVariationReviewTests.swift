import XCTest
import SwiftUI
import NetworkTestGuard
@testable import GravitySDK

@MainActor final class PatchVariationReviewTests: XCTestCase {
    let page = PageContext(type: .other, data: [], location: "/probe")
    func window() -> (UIWindow,UIViewController) {
        _ = GravityTestNetworkGuard.violations()
        let w = UIWindow(frame: UIScreen.main.bounds)
        let host = UIViewController()
        w.rootViewController = host
        w.makeKeyAndVisible()
        return (w,host)
    }

    func payload(_ id: String, _ contentId: String, empty: Bool = false) -> [String:Any] {
        let body: [String:Any] = ["contentId":contentId,"contentType":"native","deliveryMethod":"modal","variables":["elements":[["type":"text","text":contentId]]]]
        return ["campaignId":id,"variationId":contentId,"experienceId":"e","decisionId":"d","contents":empty ? [] : [body]]
    }

    func testWrongSelectorFallback() async throws {
        let f = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        let sdk = f.initialize(proxyUrl:server.url)
        sdk.setUser(userId:"local",sessionId:"session")
        let (w,h) = window()
        defer { h.dismiss(animated:false); w.isHidden = true; w.rootViewController = nil; server.stop(); withExtendedLifetime(f){} }
        let data: [[String:Any]] = [["selector":"a","payload":[payload("A","root",empty:true)]],["selector":"b","payload":[payload("B","foreign")]]]
        server.setResponseHandler { _ in .init(json:["data":data]) }
        await sdk.fetchAnchorContent(selector:"a",viewController:h)
        XCTAssertNil((h.presentedViewController as? UIHostingController<GravityModalContent>)?.rootView.content.contentId)
    }

    func testSameCampaignLaterRoot() async throws {
        let f = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(f){} }
        let sdk = f.initialize(proxyUrl:server.url)
        sdk.setUser(userId:"local",sessionId:"session")
        let data: [[String:Any]] = [["payload":[payload("B","empty",empty:true),payload("B","valid")]]]
        server.setResponseHandler { request in
            .init(json:request.path == "/choose" ? ["data":data] : ["campaigns":[["campaignId":"B"]]])
        }
        let answer = try await sdk.trackViewNoShow(pageContext:page)
        XCTAssertEqual(answer?.data.data.first?.payload.first?.contents.first?.contentId,"valid")
    }

    func testDirectPrecedence() async throws {
        let f = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(f){} }
        let sdk = f.initialize(proxyUrl:server.url)
        sdk.setUser(userId:"local",sessionId:"session")
        let data: [[String:Any]] = [["selector":"unrequested","payload":[payload("B","wrong")]],["payload":[payload("B","direct")]]]
        server.setResponseHandler { request in
            .init(json:request.path == "/choose" ? ["data":data] : ["campaigns":[["campaignId":"B"]]])
        }
        let answer = try await sdk.trackViewNoShow(pageContext:page)
        XCTAssertEqual(answer?.data.data.first?.payload.first?.contents.first?.contentId,"direct")
    }
    func testAnchorTriesNextVariationAfterPreparationRejectsFirst() async throws {
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer(); try await server.start()
        let attempts = TestRequestRecorder<String>()
        let sdk = fixture.initialize(GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil,
            inAppPreparation: InAppPreparation { content, _ in attempts.append(content.contentId); return content.contentId == "first" ? nil : content },
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json"))))
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "local", sessionId: "s")
        let data: [[String: Any]] = [["selector": "a", "payload": [payload("A", "first"), payload("B", "second")]]]
        server.setResponseHandler { _ in .init(json: ["data": data]) }
        let (window, host) = self.window()
        defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; server.stop(); withExtendedLifetime(fixture) {} }
        await sdk.fetchAnchorContent(selector: "a", viewController: host)
        XCTAssertEqual(attempts.values, ["first", "second"])
        XCTAssertEqual((host.presentedViewController as? UIHostingController<GravityModalContent>)?.rootView.content.contentId, "second")
        let request = sdk.presentationGate.passiveRequest()
        XCTAssertNotNil(sdk.presentationGate.reserve(campaignId: "A", request: request), "Rejected candidate releases its reservation")
    }
}
