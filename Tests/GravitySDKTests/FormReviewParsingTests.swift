import XCTest

@testable import GravitySDK

final class FormReviewParsingTests: XCTestCase {
    private func click(_ effect: [String: Any], defaultWhen: Any? = nil) throws -> OnClickModel {
        var route: [String: Any] = ["do": [effect]]
        if let defaultWhen { route["when"] = defaultWhen }
        let object: [String: Any] = [
            "action": "submit_form", "event": ["type": "form", "name": "form"], "default": route,
        ]
        return try FormDecoding.decode(OnClickModel.self, from: JSONSerialization.data(withJSONObject: object))
    }
    func testNonStringUrlTypesUseBrowserAndNonUrlEffectsIgnoreType() throws {
        for value: Any in [NSNull(), 7, true, ["unexpected": "object"], ["array"]] {
            for effect in ["open_url", "follow_url", "none", "close", "open_deeplink", "open_step"] {
                let action = try click([
                    "effect": effect, "url": "https://example.invalid", "deeplink": "example://form", "step": 2,
                    "type": value,
                ])
                XCTAssertEqual(action.action, .submitForm, "\(effect): \(value)")
                XCTAssertEqual(action.formAction?.defaultRoute.effects.first?.urlType, .browser)
            }
        }
        XCTAssertEqual(
            try click(["effect": "open_url", "url": "https://example.invalid", "type": "webview"]).formAction?
                .defaultRoute.effects.first?.urlType, .webview)
    }
    func testDefaultRouteIgnoresWhenWhileConditionalRoutesRemainStrict() throws {
        for value: Any in [NSNull(), 3, "bad", [:], ["all": []]] {
            XCTAssertEqual(try click(["effect": "none"], defaultWhen: value).action, .submitForm)
        }
        let raw =
            #"{"action":"submit_form","event":{"type":"f","name":"f"},"default":{"do":[{"effect":"none"}]},"routes":[{"when":{},"do":[{"effect":"close"}]}]}"#
        let malformed = try FormDecoding.decode(OnClickModel.self, from: Data(raw.utf8))
        if case .unknown = malformed.action {} else { XCTFail("Conditional route must still validate when") }
    }
}
