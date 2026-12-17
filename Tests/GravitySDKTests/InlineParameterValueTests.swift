import Foundation
import XCTest
@testable import GravitySDK

final class InlineParameterValueTests: XCTestCase {
    func testPageContextComparesTypedAttributesStructurallyWithOptionalNilFields() throws {
        let date = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 1_700_000_000))
        let values = ["date-as-string": date, "json-as-string": #"{"nested":[1,null]}"#,
                      "escaped": "quotes\" newline\n null\u{0} emoji🦈"]
        let context = PageContext(type: .other, data: [], location: "/types", attributes: values)
        let reordered = PageContext(type: .other, data: [], location: "/types",
            attributes: Dictionary(uniqueKeysWithValues: values.sorted { $0.key > $1.key }))
        XCTAssertEqual(context, reordered)
        XCTAssertNil(context.utm); XCTAssertNil(context.pageNumber); XCTAssertNil(context.lng)
        XCTAssertEqual(try JSONDecoder().decode(PageContext.self, from: JSONEncoder().encode(context)), context)
        var changed = values; changed["date-as-string"] = "different"
        XCTAssertNotEqual(context, PageContext(type: .other, data: [], location: "/types", attributes: changed))
        let _: [String: String] = context.attributes // Dynamic values are excluded by the public API type.
    }

    func testRecommendationRulesSupportEscapedStringValuesAndOptionalNilFields() throws {
        let value = RtRule(type: "include", conditions: [RtRuleCondition(field: "json",
            arguments: [RtRuleArgument(action: "eq", value: [#"{"nested":[1,null]}"#, "\u{0}\n🦈"])])])
        XCTAssertNil(value.id); XCTAssertNil(value.slots)
        XCTAssertEqual(try JSONDecoder().decode(RtRule.self, from: JSONEncoder().encode(value)), value)
        XCTAssertNotEqual(value, RtRule(type: "exclude", conditions: value.conditions))
        let _: [String] = value.conditions[0].arguments[0].value
    }
}
