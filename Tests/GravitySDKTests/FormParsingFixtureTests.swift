import XCTest

@testable import GravitySDK

final class FormParsingFixtureTests: XCTestCase {
    func testWireTokenValidationDemotesOnlyBadElementAndPreservesOrdinaryStepCompatibility() throws {
        let raw =
            #"{"data":[{"selector":"form","payload":[{"campaignId":"campaign","experienceId":"experience","variationId":"v","decisionId":"d","contents":[{"contentId":"form","deliveryMethod":"modal","contentType":"native","variables":{"elements":[null,{"type":"text-input","attributeName":"bad","maxLength":10.0},{"type":"text-input","attributeName":"good","maxLength":10},{"type":"button","text":"Next","onClick":{"action":"open_step","step":2.0}}]}}]}]},{"selector":"sibling","payload":[]}] }"#
        let response = try parseContentResponse(Data(raw.utf8))
        XCTAssertEqual(response.data.data.count, 2)
        let elements = try XCTUnwrap(response.data.data.first?.payload.first?.contents.first?.variables?.elements)
        XCTAssertEqual(elements.count, 4)
        for element in elements.prefix(2) {
            if case .unknown = element.type {} else { XCTFail("bad element must demote") }
            XCTAssertNil(element.formInput)
        }
        XCTAssertEqual(elements[2].formInput?.maxLength, 10)
        XCTAssertEqual(elements[3].onClick?.step, 2, "Ordinary native step remains lenient")
        XCTAssertEqual(response.data.data[1].selector, "sibling")
    }
    func testSharedFormParsingFixtures() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "form_parsing_vectors", withExtension: "json"))
        let vectors = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [[String: Any]]
        for vector in vectors {
            let input = vector["input"] as! [String: Any]
            let expected = vector["expectedOutcome"] as! [String: Any]
            let data =
                try (input["rawJson"] as? String).map { Data($0.utf8) } ?? JSONSerialization.data(withJSONObject: input)
            let id = vector["id"] as! String
            if vector["kind"] as? String == "onClick" {
                let action = try FormDecoding.decode(OnClickModel.self, from: data)
                if expected["action"] as? String == "submit_form" {
                    XCTAssertEqual(String(describing: action.action), "submitForm", id)
                    XCTAssertEqual(action.formAction?.routes.count, (expected["routes"] as? [Any])?.count, id)
                } else if case .unknown = action.action {
                } else {
                    XCTFail(id)
                }
                XCTAssertEqual(action.closeOnClick, expected["closeOnClick"] as? Bool, id)
            } else if vector["kind"] as? String == "element" {
                let element = try FormDecoding.decode(Element.self, from: data)
                let unknown: Bool
                if case .unknown = element.type { unknown = true } else { unknown = false }
                XCTAssertEqual(unknown, expected["type"] as? String == "unknown", id)
                if !unknown {
                    XCTAssertNotNil(element.formInput, id)
                    if let required = expected["required"] as? Bool {
                        XCTAssertEqual(element.formInput?.required, required, id)
                    }
                    if let maximum = expected["maxLength"] as? Int {
                        XCTAssertEqual(element.formInput?.maxLength, maximum, id)
                    }
                    if expected["minLength"] is NSNull { XCTAssertNil(element.formInput?.minLength, id) }
                    if let options = expected["optionsOnClick"] as? [Any] {
                        XCTAssertEqual(element.formInput?.options?.count, options.count, id)
                        XCTAssertTrue(element.formInput?.options?.allSatisfy { $0.onClick == nil } == true, id)
                    }
                }
            }
        }
    }
}
