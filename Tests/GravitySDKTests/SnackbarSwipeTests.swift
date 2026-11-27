import XCTest
import SwiftUI
@testable import GravitySDK

final class SnackbarSwipeTests: XCTestCase {
    func testFastUpDismisses() {
        XCTAssertTrue(snackbarSwipeDismisses(translation: CGSize(width: 0, height: -40),
            predictedEnd: CGSize(width: 0, height: -100), duration: 0.3))
    }

    func testSlowUpDoesNotDismiss() {
        XCTAssertFalse(snackbarSwipeDismisses(translation: CGSize(width: 0, height: -40),
            predictedEnd: CGSize(width: 0, height: -55), duration: 0.3))
    }

    func testDownDoesNotDismiss() {
        XCTAssertFalse(snackbarSwipeDismisses(translation: CGSize(width: 0, height: 40),
            predictedEnd: CGSize(width: 0, height: 100), duration: 0.3))
    }

    func testThresholdIsStrictlyFasterThanOneHundredPointsPerSecond() {
        XCTAssertFalse(snackbarSwipeDismisses(translation: CGSize(width: 0, height: -40),
            predictedEnd: CGSize(width: 0, height: -70), duration: 0.3))
        XCTAssertTrue(snackbarSwipeDismisses(translation: CGSize(width: 0, height: -40),
            predictedEnd: CGSize(width: 0, height: -71), duration: 0.3))
    }

    func testHorizontalSwipeDoesNotDismiss() {
        XCTAssertFalse(snackbarSwipeDismisses(translation: CGSize(width: 200, height: 0),
            predictedEnd: CGSize(width: 500, height: 0), duration: 0.3))
    }

    func testZeroDurationUsesMinimumSampleInterval() {
        XCTAssertTrue(snackbarSwipeDismisses(translation: .zero,
            predictedEnd: CGSize(width: 0, height: -2), duration: 0))
        XCTAssertFalse(snackbarSwipeDismisses(translation: .zero,
            predictedEnd: .zero, duration: 0))
    }
}
