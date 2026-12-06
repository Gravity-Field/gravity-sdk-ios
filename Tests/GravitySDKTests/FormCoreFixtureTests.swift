import XCTest

@testable import GravitySDK

final class FormCoreFixtureTests: XCTestCase {
    private func vectors(_ name: String) throws -> [[String: Any]] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json"))
        return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [[String: Any]]
    }
    private func decode<T: Decodable>(_ type: T.Type, _ object: Any) throws -> T {
        try FormDecoding.decode(
            type, from: JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed]))
    }
    func testSharedConditionVectors() throws {
        for vector in try vectors("condition_vectors") {
            let expected = vector["expectedOutcome"] as! [String: Any]
            let condition = try? decode(FormCondition.self, vector["condition"]!)
            XCTAssertEqual(condition != nil, expected["parsed"] as? Bool, vector["id"] as! String)
            if let result = expected["result"] as? Bool {
                XCTAssertEqual(
                    condition?.evaluate(try decode([String: JSONValue].self, vector["state"] ?? [:])), result,
                    vector["id"] as! String)
            }
        }
    }
    func testSharedInputValidityVectors() throws {
        for vector in try vectors("input_validity_vectors") {
            var object = vector["input"] as! [String: Any]
            object["attributeName"] = "value"
            let input = try decode(FormInput.self, object)
            let value = try decode(JSONValue.self, vector["value"]!)
            XCTAssertEqual(
                input.isValid(value), (vector["expectedOutcome"] as! [String: Any])["valid"] as? Bool,
                vector["id"] as! String)
        }
    }
    func testSharedEventVectorsExecuteAcceptedSubmission() async throws {
        for vector in try vectors("form_event_vectors") {
            let expected = vector["expectedOutcome"] as! [String: Any]
            let action = try decode(
                FormAction.self,
                [
                    "event": vector["eventSpec"] ?? ["type": "test", "name": "test"],
                    "default": ["do": [vector["effect"] ?? ["effect": "none"]]],
                ])
            let session = FormSession()
            let state = try decode([String: JSONValue].self, vector["state"] ?? [:])
            for (name, value) in state where name != "submitted" { session.setValue(value, for: name) }
            if let inputs = vector["visibleInputs"] as? [[String: Any]] {
                let elements = try inputs.map { try decode(Element.self, $0) }
                let accepted = session.beginSubmission(action: action, elements: elements, variation: nil)
                if expected["eventCount"] as? Int == 0 {
                    XCTAssertNil(accepted)
                    XCTAssertFalse(session.isFinished)
                    XCTAssertNil(session.state["submitted"])
                } else {
                    let accepted = try XCTUnwrap(accepted)
                    var closes = 0
                    var callbacks = 0
                    await session.executeEffects(accepted) { _ in
                        if session.finish(.submitted) { closes += 1 }
                        callbacks += 1
                        throw NSError(domain: "host", code: 1)
                    }
                    XCTAssertEqual(closes, expected["closeCount"] as? Int)
                    XCTAssertEqual(callbacks, expected["navigationCallbackCount"] as? Int)
                    XCTAssertEqual(session.isSubmitting, expected["isSubmitting"] as? Bool)
                    XCTAssertEqual(session.isFinished, expected["finished"] as? Bool)
                }
                continue
            }
            let names = vector["visibleInputAttributeNames"] as! [String]
            let elements = try names.filter { $0 != "submitted" }.map { name in
                try decode(Element.self, ["type": "text-input", "attributeName": name])
            }
            let variation = vector["variation"] as! [String: String]
            let binding = CampaignVariation(
                campaignId: variation["campaignId"]!, experienceId: variation["experienceId"]!, variationId: "v",
                decisionId: "d")
            let submission = try XCTUnwrap(
                session.beginSubmission(action: action, elements: elements, variation: binding), vector["id"] as! String
            )
            let event = try JSONSerialization.jsonObject(with: JSONEncoder().encode(submission.event)) as! NSDictionary
            XCTAssertEqual(event, expected["event"] as? NSDictionary, vector["id"] as! String)
            XCTAssertEqual(session.state["submitted"], .string(expected["submittedState"] as! String))
            XCTAssertTrue(session.isSubmitting)
            session.endSubmit()
            XCTAssertFalse(session.isSubmitting)
        }
    }
}
