import XCTest

@testable import GravitySDK

final class FormInlineContextTests: XCTestCase {
    @MainActor func testInlineFormDestinationUsesContextOfCurrentAcceptedLoad() throws {
        let state = InlineContentState<String>()
        state.appear()
        let original = PageContext(type: .other, data: [], location: "/original")
        let load = try XCTUnwrap(state.begin())
        XCTAssertFalse(state.complete(load, value: "campaign", height: 50, pageContext: original))
        XCTAssertEqual(state.pageContext, original)
        state.pageContextChanged()
        XCTAssertNil(state.value)
        XCTAssertNil(state.pageContext)
        let next = try XCTUnwrap(state.begin())
        state.pageContextChanged()
        XCTAssertFalse(
            state.complete(
                next, value: "stale", height: 100,
                pageContext: PageContext(type: .other, data: [], location: "/stale")))
        XCTAssertNil(state.pageContext)
        let replacement = PageContext(type: .other, data: [], location: "/replacement")
        let current = try XCTUnwrap(state.begin())
        XCTAssertFalse(state.complete(current, value: "new-campaign", height: 60, pageContext: replacement))
        XCTAssertEqual(state.pageContext, replacement)
    }
}
