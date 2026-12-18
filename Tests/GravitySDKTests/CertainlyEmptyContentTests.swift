import XCTest
import UIKit
import SwiftUI
@testable import GravitySDK

@MainActor final class CertainlyEmptyContentTests: XCTestCase {
    func testBackgroundCardsAndPaddingSizedButtonsAreAccepted() throws {
        let fixture = TemporarySDKFixture(), sdk = fixture.initialize()
        let card: [String: Any] = ["type": "itemsContainer", "itemCard": ["template": [
            "frameUI": ["container": ["style": ["backgroundImage": "http://127.0.0.1/picture", "size": ["width": 120, "height": 120]]]], "elements": []]]]
        for method in ["modal", "bottomSheet", "fullScreen"] {
            for element in [card,
                ["type": "button", "text": "", "style": ["padding": ["top": 20, "bottom": 20, "left": 30, "right": 30]]],
                ["type": "button", "text": "", "style": ["size": ["height": 50], "padding": ["top": 20]]],
                ["type": "button", "text": "", "style": ["layoutWidth": "match_parent", "padding": ["top": 20]]]] {
                let json: [String: Any] = ["contentId": "visible", "deliveryMethod": method, "contentType": "native",
                    "items": [["id": "item", "values": ["name": "Name"]]], "variables": ["elements": [element]]]
                let content = try JSONDecoder().decode(CampaignContent.self, from: JSONSerialization.data(withJSONObject: json))
                let host = UIViewController(), window = UIWindow(frame: UIScreen.main.bounds)
                window.rootViewController = host; window.makeKeyAndVisible()
                defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
                XCTAssertTrue(sdk.showBackendContent(host, content, Campaign()), "\(method), \(element)")
                XCTAssertNotNil(host.presentedViewController)
            }
        }
    }

    func testItemClickOpensLiteralSnackbarTextAndImage() async throws {
        for element in [Element(type: .text, text: "ADDED"), Element(type: .image, src: "http://127.0.0.1/picture")] {
            let fixture = TemporarySDKFixture(), sdk = fixture.initialize()
            let source = CampaignContent(contentId: "source", deliveryMethod: .modal, contentType: "native", step: nil,
                variables: Variables(elements: [Element(type: .itemsContainer)]), items: [Item(id: "item", values: ["name": "Name"])])
            let target = CampaignContent(contentId: "snackbar", templateSystemName: .snackbar1, deliveryMethod: .snackBar, contentType: "native", step: 1,
                variables: Variables(frameUI: FrameUI(container: Container()), elements: [element]))
            let campaign = Campaign(payload: [CampaignVariation(campaignId: "c", experienceId: "e", variationId: "v", decisionId: "d", contents: [source, target])])
            let host = UIViewController(), window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = host; window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil; withExtendedLifetime(fixture) {} }
            let presentation = InAppPresentation(performDismiss: { $0(true) }, didDismiss: { _ in })
            sdk.onClickHandler(onClickModel: OnClickModel(action: .openStep, step: 1, itemId: "item"), content: source, campaign: campaign,
                viewController: host, sourcePresentation: presentation, dismissForStep: { presentation.close(completion: $0) })
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual((host.children.first as? UIHostingController<GravitySnackbarContent>)?.rootView.content.contentId, "snackbar")
        }
    }

    func testNullUnknownAndEmptyProductsStayRejected() throws {
        let fixture = TemporarySDKFixture(); _ = fixture.initialize()
        for elements: [Any] in [[NSNull()], [["type": "future"]], [["type": "productsContainer"]]] {
            let json: [String: Any] = ["contentId": "empty", "deliveryMethod": "fullScreen", "contentType": "native", "variables": ["elements": elements]]
            let value = try JSONDecoder().decode(CampaignContent.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertFalse(value.canRenderInApp())
        }
        withExtendedLifetime(fixture) {}
    }
}
