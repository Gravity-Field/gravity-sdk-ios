import XCTest
@testable import GravitySDK

final class ItemCardChildTapTests: XCTestCase {
    func testBindingCopiesAllFieldsAndOverridesTemplateItemID() throws {
        for templateID: String? in [nil, "wrong"] {
            let action = OnClickModel(action: .openStep, copyData: "copy", step: 3, itemId: templateID,
                url: "http://127.0.0.1/target", type: .webview, deeplink: "local://target", closeOnClick: false)
            var dispatched: [OnClickModel] = []
            let card = GravityElementsInCard(elements: [], onClickCallback: { dispatched.append($0) }, item: Item(id: "004"))
            card.onClickCallback(action)
            XCTAssertEqual(dispatched.count, 1)
            let selected = try XCTUnwrap(dispatched.first)
            XCTAssertEqual(selected.itemId, "004")
            XCTAssertEqual(selected.action, action.action)
            XCTAssertEqual(selected.copyData, action.copyData)
            XCTAssertEqual(selected.step, action.step)
            XCTAssertEqual(selected.url, action.url)
            XCTAssertEqual(selected.type, action.type)
            XCTAssertEqual(selected.deeplink, action.deeplink)
            XCTAssertEqual(selected.closeOnClick, action.closeOnClick)
            XCTAssertEqual(action.itemId, templateID)
        }
    }
}
