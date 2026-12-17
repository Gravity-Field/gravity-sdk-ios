import XCTest
@testable import GravitySDK

final class PushRegistrationTests: XCTestCase {
    @MainActor func testGrantedPermissionRegistersWithoutOpeningSettings() {
        var calls: [String] = []
        GravitySDK.finishPushAuthorization(granted: true, register: { calls.append("register") },
            openSettings: { calls.append("settings") })
        XCTAssertEqual(calls, ["register"])
    }

    @MainActor func testRefusedPermissionKeepsRegistrationThenSettings() {
        var calls: [String] = []
        GravitySDK.finishPushAuthorization(granted: false, register: { calls.append("register") },
            openSettings: { calls.append("settings") })
        XCTAssertEqual(calls, ["register", "settings"])
    }
}
