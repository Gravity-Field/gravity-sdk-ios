import XCTest
@testable import GravitySDK

final class TooltipFenceTests: XCTestCase {
    func testVisibleNonDurableFenceSurvivesTooltipDetachLikeModalClose() throws {
        for tooltip in [false, true] {
            var time: TimeInterval = 0
            let gate = InAppPresentationGate(now: { time })
            let first = try XCTUnwrap(gate.reserve(campaignId: "campaign", request: gate.passiveRequest(), hostOwned: tooltip))
            XCTAssertTrue(gate.present(first, contentIds: ["content"]) { true })
            if tooltip { gate.attached(contentId: "content") }
            gate.visible(contentId: "content")
            if tooltip { gate.detached(contentId: "content") } else { gate.closed(contentId: "content") }
            XCTAssertNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()), "visible fence must survive physical removal")
            time = 59
            XCTAssertNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()))
            time = 60
            XCTAssertNotNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()))
        }
    }

    func testAttachedFenceSurvivesEveryAcknowledgementAndDiscardPastTimeout() throws {
        for action in ["acknowledgeDelivery", "acknowledged", "discardDelivery"] {
            var time: TimeInterval = 0
            var queued = false
            let gate = InAppPresentationGate(now: { time })
            gate.deliveryScope = { "scope" }; gate.deliveryPending = { _ in queued }
            let first = try XCTUnwrap(gate.reserve(campaignId: "campaign", request: gate.passiveRequest(), hostOwned: true))
            XCTAssertTrue(gate.present(first, contentIds: ["content"]) { true })
            gate.attached(contentId: "content")
            queued = true; gate.visible(contentId: "content", durable: true); queued = false
            switch action {
            case "acknowledgeDelivery": gate.acknowledgeDelivery(scope: "scope", campaignId: "campaign", contentId: "content")
            case "acknowledged": gate.acknowledged(contentId: "content")
            default: gate.discardDelivery(scope: "scope", campaignId: "campaign", contentId: "content")
            }
            XCTAssertNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()), action)
            time = 120
            XCTAssertNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()), action)
            gate.detached(contentId: "content")
            XCTAssertNotNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()), action)
        }
    }

    func testDiscardedAttachedDeliveryStillKeepsUnexpiredVisibleFenceAfterClose() throws {
        var time: TimeInterval = 0
        let gate = InAppPresentationGate(now: { time })
        gate.deliveryScope = { "scope" }
        let first = try XCTUnwrap(gate.reserve(campaignId: "campaign", request: gate.passiveRequest(), hostOwned: true))
        XCTAssertTrue(gate.present(first, contentIds: ["content"]) { true })
        gate.attached(contentId: "content"); gate.visible(contentId: "content", durable: true)
        gate.discardDelivery(scope: "scope", campaignId: "campaign", contentId: "content")
        gate.detached(contentId: "content")
        XCTAssertNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()))
        time = 60
        XCTAssertNotNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()))
    }
}


extension TooltipFenceTests {
    func testOrdinaryVisibleFrameRetainsMainAcknowledgementDeadline() throws {
        var time: TimeInterval = 0
        let gate = InAppPresentationGate(now: { time })
        let first = try XCTUnwrap(gate.reserve(campaignId: "ordinary", request: gate.passiveRequest()))
        XCTAssertTrue(gate.present(first, contentIds: ["content"]) { true })
        time = 50
        gate.visible(contentId: "content")
        gate.closed(contentId: "content")
        time = 60
        XCTAssertNotNil(gate.reserve(campaignId: "ordinary", request: gate.passiveRequest()))
    }
}
