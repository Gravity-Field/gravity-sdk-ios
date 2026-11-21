import XCTest
@testable import GravitySDK

/// Row 25 / N1: invalid settings throw `OfflineQueueError.invalidSettings` in any build, and
/// nothing is clamped any more. The defaults need no `try`.
final class OfflineQueueSettingsTests: XCTestCase {
    func testInvalidSettingsAreRejected() {
        XCTAssertEqual(OfflineQueueSettings.validationFailure(maxEntries: 0, maxAge: 1), "maxEntries must be positive")
        XCTAssertEqual(OfflineQueueSettings.validationFailure(maxEntries: -1, maxAge: 1), "maxEntries must be positive")
        for age in [0, -1, .infinity, -.infinity, .nan] as [TimeInterval] {
            XCTAssertEqual(OfflineQueueSettings.validationFailure(maxEntries: 1, maxAge: age),
                           "maxAge must be a positive finite number", "\(age)")
        }
        XCTAssertNil(OfflineQueueSettings.validationFailure(maxEntries: 500, maxAge: 604_800))
        XCTAssertNil(OfflineQueueSettings.validationFailure(maxEntries: 1, maxAge: 0.001))
    }

    func testThrowingInitRejectsInvalidValues() {
        for (entries, age) in [(0, 1.0), (-5, 1.0), (1, 0), (1, -1), (1, .infinity), (1, .nan)] as [(Int, TimeInterval)] {
            XCTAssertThrowsError(try OfflineQueueSettings(maxEntries: entries, maxAge: age), "\(entries) \(age)") { error in
                guard case OfflineQueueError.invalidSettings(let message) = error else {
                    return XCTFail("unexpected error \(error)")
                }
                XCTAssertEqual(message, OfflineQueueSettings.validationFailure(maxEntries: entries, maxAge: age))
            }
        }
        XCTAssertThrowsError(try OfflineQueueSettings(enabled: false, maxAge: 0), "maxAge 0 is no \"online only\" mode")
    }

    func testValidValuesAreKeptAsGiven() throws {
        let settings = try OfflineQueueSettings(enabled: false, maxEntries: 1, maxAge: 0.5)
        XCTAssertFalse(settings.enabled)
        XCTAssertEqual(settings.maxEntries, 1)
        XCTAssertEqual(settings.maxAge, 0.5)
    }

    func testDefaultsNeedNoTry() throws {
        let defaults = OfflineQueueSettings()
        XCTAssertTrue(defaults.enabled)
        XCTAssertEqual(defaults.maxEntries, 500)
        XCTAssertEqual(defaults.maxAge, 604_800)
        XCTAssertEqual(try OfflineQueueSettings(enabled: true), defaults)
    }
}
