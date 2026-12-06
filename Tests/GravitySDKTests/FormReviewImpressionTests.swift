import XCTest

@testable import GravitySDK

final class FormReviewImpressionTests: XCTestCase {
    func testExplicitCloseCannotManufactureAnUnobservedOrDuplicateVisibleFrame() {
        var confirmations = 0
        let impression = ModalImpressionSession(
            confirm: {
                confirmations += 1
                return true
            }, release: {})
        for _ in 0..<5 { impression.explicitClose() }
        impression.confirmFrame(isActive: false)
        XCTAssertEqual(confirmations, 0)
        XCTAssertFalse(impression.hasFired)
        impression.confirmFrame(isActive: true)
        for _ in 0..<5 {
            impression.explicitClose()
            impression.confirmFrame(isActive: true)
        }
        XCTAssertEqual(confirmations, 1)
        XCTAssertTrue(impression.hasFired)
    }
}
