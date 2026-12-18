import XCTest
import UIKit
@testable import GravitySDK

@MainActor final class BackgroundPictureContentTests: XCTestCase {
    private func id(_ controller: UIViewController?) -> String? {
        if let c = controller as? InAppHostingController<GravityModalContent> { return c.rootView.content.contentId }
        if let c = controller as? InAppHostingController<GravityBottomSheetContent> { return c.rootView.content.contentId }
        return (controller as? InAppHostingController<GravityFullScreenContent>)?.rootView.content.contentId
    }
    private func automatic(_ method: DeliveryMethod) async throws {
        for elements in [[ ["type": "future-element"] ], [["type": "productsContainer"]], []] {
            for picture in [true, false] {
                for padded in [true, false] {
                    let fixture = TemporarySDKFixture(), server = try RecordingServer()
                    try await server.start()
                    let sdk = fixture.initialize(proxyUrl: server.url)
                    sdk.setUser(userId: "local", sessionId: "session")
                    server.setResponseHandler { request in
                        if request.path == "/picture" { return .init(json: [:], rawBody: UIImage(systemName: "square.fill")!.pngData(), headers: ["Content-Type": "image/png"]) }
                        if request.path == "/visit" {
                            return .init(json: ["campaigns": [["campaignId": "A", "priority": 2], ["campaignId": "B", "priority": 1]]])
                        }
                        let selected = (request.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String ?? "invalid"
                        var style: [String: Any] = picture && selected == "A" ? ["backgroundImage": server.url + "/picture"] : [:]
                        if padded { style["padding"] = ["top": 20, "bottom": 10] }
                        let root: [String: Any] = ["contentId": selected, "deliveryMethod": String(describing: method), "contentType": "native",
                        "products": ["strategyId": "s", "fallback": false, "slots": []],
                        "variables": ["frameUI": ["container": ["style": style]],
                        "elements": selected == "A" ? elements : [["type": "text", "text": "B"]]]]
                        return .init(json: ["data": [["payload": [["campaignId": selected, "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [root]]]]]])
                    }
                    let host = UIViewController(), window = UIWindow(frame: UIScreen.main.bounds)
                    window.rootViewController = host; window.makeKeyAndVisible()
                    defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; server.stop(); withExtendedLifetime(fixture) {} }
                    await sdk.trackViewTask(pageContext: .init(type: .other, data: [], location: "/picture"), viewController: host)?.value
                    let accepted = picture && (!elements.isEmpty || method == .fullScreen || padded)
                    XCTAssertEqual(id(host.presentedViewController), accepted ? "A" : "B", "\(method), \(elements), picture=\(picture)")
                    XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.compactMap {
                        ($0.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String
                    }, accepted ? ["A"] : ["A", "B"])
                }
            }
        }
    }
    func testAutomaticModalPictureOnlyContent() async throws { try await automatic(.modal) }
    func testAutomaticSheetPictureOnlyContent() async throws { try await automatic(.bottomSheet) }
    func testAutomaticFullScreenPictureOnlyContent() async throws { try await automatic(.fullScreen) }

    func testOpenStepAcceptsPictureOnlyTargetsWithArea() async throws {
        for method: DeliveryMethod in [.modal, .bottomSheet, .fullScreen] {
            for padded in [false, true] {
                let fixture = TemporarySDKFixture(), server = try RecordingServer()
                try await server.start()
                server.setResponseHandler { _ in .init(json: [:], rawBody: UIImage(systemName: "square.fill")!.pngData(), headers: ["Content-Type": "image/png"]) }
                let sdk = fixture.initialize()
                sdk.setUser(userId: "local", sessionId: "session")
                let host = UIViewController(), window = UIWindow(frame: UIScreen.main.bounds)
                window.rootViewController = host; window.makeKeyAndVisible()
                defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; server.stop(); withExtendedLifetime(fixture) {} }
                let target = CampaignContent(contentId: "picture-target", deliveryMethod: method, contentType: "native", step: 1,
                variables: Variables(frameUI: FrameUI(container: Container(style: Style(backgroundImage: server.url + "/picture", padding: padded ? GravityPadding(top: 20, bottom: 10) : nil))), elements: []))
                let source = CampaignContent(contentId: "source", deliveryMethod: method, contentType: "native", step: nil,
                variables: Variables(elements: [Element(type: .text, text: "Source")]))
                let campaign = Campaign(payload: [CampaignVariation(campaignId: "c", experienceId: "e", variationId: "v", decisionId: "d", contents: [source, target])])
                // Complete source removal synchronously: package XCTest cannot finish UIKit dismissal animations.
                let presentation = InAppPresentation(performDismiss: { $0(true) }, didDismiss: { _ in })
                sdk.onClickHandler(onClickModel: OnClickModel(action: .openStep, step: 1), content: source, campaign: campaign,
                viewController: host, sourcePresentation: presentation, dismissForStep: { presentation.close(completion: $0) })
                try await Task.sleep(nanoseconds: 100_000_000)
                XCTAssertEqual(id(host.presentedViewController), method == .fullScreen || padded ? "picture-target" : nil, "\(method)")
            }
        }
    }
    func testBlankPicturesAndOtherRenderersKeepTheirRules() {
        for method: DeliveryMethod in [.modal, .bottomSheet, .fullScreen, .snackBar, .tooltip] {
            for background in ["", " \n\t", "http://127.0.0.1/picture"] {
                let value = CampaignContent(contentId: "c", templateSystemName: .snackbar1, deliveryMethod: method, contentType: "native", step: nil,
                variables: Variables(frameUI: FrameUI(container: Container(style: Style(backgroundImage: background))), elements: []))
                XCTAssertEqual(value.canRenderInApp(anchored: true), method == .fullScreen && !background.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}
