import XCTest
import UIKit
@testable import GravitySDK

final class TooltipTransitionTests: XCTestCase {
    func testScopeHoldsReservationDuringTransferAndUntilEveryRetainedOwnerCloses() throws {
        let gate = InAppPresentationGate()
        let reservation = try XCTUnwrap(gate.reserve(campaignId: "campaign", request: gate.passiveRequest(), hostOwned: true))
        XCTAssertTrue(gate.present(reservation, contentIds: ["tooltip", "destination"]) { true })
        let scope = TooltipPresentationScope(gate: gate, contentId: "tooltip", valid: { true })
        let source = TooltipPresentationAttachment(scope)
        gate.visible(contentId: "tooltip")
        gate.acknowledged(contentId: "tooltip")
        scope.beginTransfer()
        source.finish()
        XCTAssertNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()))
        let destination = TooltipPresentationAttachment(scope)
        let retained = TooltipPresentationAttachment(scope)
        scope.endTransfer()
        destination.finish()
        XCTAssertNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()))
        retained.finish()
        XCTAssertNotNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()))
    }

    func testFailedTransferAndUnattachedOwnerDisposalReleaseWithoutAVisibleBarrier() throws {
        let gate = InAppPresentationGate()
        let reservation = try XCTUnwrap(gate.reserve(campaignId: "campaign", request: gate.passiveRequest(), hostOwned: true))
        XCTAssertTrue(gate.present(reservation, contentIds: ["tooltip"]) { true })
        let scope = TooltipPresentationScope(gate: gate, contentId: "tooltip", valid: { true })
        var source: TooltipPresentationAttachment? = TooltipPresentationAttachment(scope)
        scope.beginTransfer()
        source?.finish(); source = nil
        XCTAssertNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()))
        scope.endTransfer()
        XCTAssertNotNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()))
    }

}
