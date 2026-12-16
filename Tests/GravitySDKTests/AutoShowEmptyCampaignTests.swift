import XCTest
import UIKit
@testable import GravitySDK

final class AutoShowEmptyCampaignTests: XCTestCase {
    @MainActor func testEmptyRootSkipsItsDelayAndImpressionAndTriesNextPriority() async throws {
        for event in [false, true] {
            for empty in ["variables", "elements", "empty"] {
                let harness = try await EmptyCampaignHarness()
                defer { harness.close() }
                harness.server.setResponseHandler { request in
                    if request.path == "/visit" || request.path == "/event" {
                        // Deliberately return ascending order to exercise priority sorting.
                        return .init(json: ["campaigns": [["campaignId": "B", "priority": 1],
                            ["campaignId": "A", "priority": 2, "delayTime": 60_000]]])
                    }
                    let id = (request.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String ?? "invalid"
                    return .init(json: EmptyCampaignHarness.response(id, empty: id == "A" ? empty : nil))
                }
                await harness.run(event: event)
                XCTAssertEqual(harness.choices, ["A", "B"], "event=\(event), \(empty)")
                let modal = harness.host.presentedViewController as? InAppHostingController<GravityModalContent>
                XCTAssertEqual(modal?.rootView.content.contentId, "B")
                XCTAssertEqual(harness.waits.values.count, 0)
                XCTAssertFalse(harness.server.recorded.contains { $0.path.contains("impression/A") })
            }
        }
    }

    @MainActor func testEmptyRootReleasesReservationForAnotherEventOnSameScreen() async throws {
        for event in [false, true] {
            let harness = try await EmptyCampaignHarness()
            defer { harness.close() }
            let count = TestRequestRecorder<Int>()
            harness.server.setResponseHandler { request in
                if request.path == "/visit" || request.path == "/event" {
                    return .init(json: ["campaigns": [["campaignId": "A", "delayTime": 60_000]]])
                }
                count.append(1)
                return .init(json: EmptyCampaignHarness.response("A", empty: count.values.count == 1 ? "empty" : nil))
            }
            await harness.run(event: event)
            XCTAssertNil(harness.host.presentedViewController)
            XCTAssertTrue(harness.waits.values.isEmpty)
            await harness.run(event: true)
            XCTAssertEqual(harness.choices, ["A", "A"])
            XCTAssertNotNil(harness.host.presentedViewController)
        }
    }

    @MainActor func testInvalidatedEmptyCandidateStopsBeforeNextCampaign() async throws {
        for event in [false, true] {
            for invalidation in ["cancel", "user", "screen", "lock", "newer"] {
                let harness = try await EmptyCampaignHarness()
                defer { harness.close() }
                var automatic: Task<Void, Never>?
                harness.server.setResponseHandler { request in
                    if request.path == "/visit" || request.path == "/event" {
                        return .init(json: ["campaigns": [["campaignId": "A", "priority": 2], ["campaignId": "B", "priority": 1]]])
                    }
                    let gate = DispatchGroup(); gate.enter()
                    Task { @MainActor in
                        switch invalidation {
                        case "cancel": automatic?.cancel()
                        case "user": harness.sdk.setUser(userId: "replacement", sessionId: "replacement")
                        case "screen": harness.window.rootViewController = UIViewController()
                        case "lock": harness.sdk.lockPresentation()
                        default:
                            // A newer tracked screen invalidates the previous automatic request immediately.
                            let next = harness.sdk.trackViewTask(pageContext: .init(type: .other, data: [], location: "/newer"), viewController: harness.host)
                            next?.cancel()
                        }
                        gate.leave()
                    }
                    return .init(json: EmptyCampaignHarness.response("A", empty: "empty"), sendAfter: gate)
                }
                automatic = harness.start(event: event)
                await automatic?.value
                XCTAssertEqual(harness.choices, ["A"], "event=\(event), \(invalidation)")
                XCTAssertNil(harness.host.presentedViewController)
                XCTAssertTrue(harness.waits.values.isEmpty)
                XCTAssertFalse(harness.server.recorded.contains { $0.path.contains("impression/") })
            }
        }
    }
}

@MainActor private final class EmptyCampaignHarness {
    let fixture = TemporarySDKFixture()
    let sdk: GravitySDK
    let server: RecordingServer
    let host = UIViewController()
    let window = UIWindow(frame: UIScreen.main.bounds)
    let waits = TestRequestRecorder<UInt64>()
    private var time: UInt64 = 0
    let page = PageContext(type: .other, data: [], location: "/empty")

    init() async throws {
        server = try RecordingServer(); try await server.start()
        sdk = fixture.initialize(proxyUrl: server.url)
        sdk.setUser(userId: "local", sessionId: "session")
        sdk.campaignDelayTiming = CampaignDelayTiming(now: { [unowned self] in self.time }, sleep: { [unowned self] value in
            self.waits.append(value); self.time += value
        })
        window.rootViewController = host; window.makeKeyAndVisible()
    }
    func start(event: Bool) -> Task<Void, Never>? {
        event ? sdk.triggerEventTask(events: [], pageContext: page, viewController: host)
            : sdk.trackViewTask(pageContext: page, viewController: host)
    }
    func run(event: Bool) async { await start(event: event)?.value }
    var choices: [String] {
        server.recorded.filter { $0.path == "/choose" }.compactMap {
            ($0.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String
        }
    }
    func close() {
        host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil
        sdk.campaignDelayTiming = CampaignDelayTiming()
        server.stop()
    }
    nonisolated static func response(_ id: String, empty: String?) -> [String: Any] {
        var root: [String: Any] = ["contentId": id, "deliveryMethod": "modal", "contentType": "native"]
        if empty == nil { root["variables"] = ["elements": [["type": "text", "text": id]]] }
        if empty == "elements" { root["variables"] = [:] as [String: Any] }
        if empty == "empty" { root["variables"] = ["elements": []] }
        // A renderable later step must never replace the selected empty root.
        let later: [String: Any] = ["contentId": id + "-step", "deliveryMethod": "modal", "contentType": "native", "step": 1,
            "variables": ["elements": [["type": "text", "text": "later"]]]]
        return ["data": [["payload": [["campaignId": id, "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [later, root]]]]]]
    }
}
