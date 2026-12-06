import XCTest

@testable import GravitySDK

final class FormInlineContextTests: XCTestCase {
    @MainActor func testDisplayedInlineRetainsOriginalPageContextForFormDestination() throws {
        let state = InlineContentState<String>()
        state.appear()
        let original = PageContext(type: .other, data: [], location: "/original")
        let load = try XCTUnwrap(state.begin())
        XCTAssertFalse(state.complete(load, value: "campaign", height: 50, pageContext: original))
        state.pageContextChanged()
        XCTAssertNil(state.begin(), "Existing inline content remains under the native policy")
        XCTAssertEqual(state.pageContext, original)
        state.clear()
        XCTAssertNil(state.pageContext)
        let next = try XCTUnwrap(state.begin())
        state.pageContextChanged()
        XCTAssertTrue(
            state.complete(
                next, value: "stale", height: 100,
                pageContext: PageContext(type: .other, data: [], location: "/stale")))
        XCTAssertNil(state.pageContext)
    }
}
