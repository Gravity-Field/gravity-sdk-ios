import XCTest
import UIKit
@testable import GravitySDK

final class FormActionScopeTests: XCTestCase {
    @MainActor func testUnknownActionsKeepMainCloseRulesOutsideActualForms() throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        for method: DeliveryMethod in [.modal, .bottomSheet, .fullScreen, .snackBar, .tooltip] {
            for isForm in [false, true] where method != .snackBar || !isForm {
                for closeOnClick in [false, true] {
                    let field = try FormDecoding.decode(Element.self, from: Data(#"{"type":"text-input","attributeName":"text"}"#.utf8))
                    let content = CampaignContent(contentId: "c", deliveryMethod: method, contentType: "native", step: nil,
                                                  variables: Variables(elements: isForm ? [field] : []))
                    let campaign = Campaign()
                    let opening = FormOpening(session: FormSession(hasFormElements: isForm), content: content,
                                              binding: content, campaign: campaign)
                    var dismissals = 0
                    sdk.onClickHandler(onClickModel: OnClickModel(action: .unknown("future-action"), closeOnClick: closeOnClick),
                        content: content, campaign: campaign, viewController: UIViewController(), formOpening: opening,
                        dismissCallback: { dismissals += 1 })
                    XCTAssertEqual(dismissals, !isForm && closeOnClick ? 1 : 0, "\(method), form=\(isForm), close=\(closeOnClick)")
                }
            }
        }
    }
}
