import XCTest
import UIKit
@testable import GravitySDK

final class AutoShowFreshnessTests: XCTestCase {
    @MainActor func testAutomaticAgeIsCheckedBeforePreparationIncludingPreparation014() async throws {
        struct Scenario {
            let name: String
            let visit: UInt64
            let choose: UInt64
            let delay: Int
            let preparation: UInt64
            let shown: Bool
            let chooses: Int
            var invalidation: String? = nil
            var jumpAfterDelay: UInt64? = nil
        }
        // Delay allowances follow the actual clamped wait and native nanosecond cap.
        let second: UInt64 = 1_000_000_000
        let fixtureURL = try XCTUnwrap(Bundle.module.url(forResource: "preparation", withExtension: "json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fixtureURL)) as? [String: Any])
        let vectors = try XCTUnwrap(root["vectors"] as? [[String: Any]])
        let vector = try XCTUnwrap(vectors.first { $0["id"] as? String == "PREPARATION-014" })
        XCTAssertEqual(vector["scenarioIds"] as? [String], ["D-012"])
        let input = try XCTUnwrap(vector["input"] as? [String: Int])
        let expected = try XCTUnwrap(vector["expectedOutcome"] as? [String: Any])
        XCTAssertEqual(expected["freshnessCheckedAfterPreparation"] as? Bool, false)
        let milliseconds: UInt64 = 1_000_000
        let fixtureScenario = Scenario(name: "PREPARATION-014", visit: UInt64(try XCTUnwrap(input["fetchElapsedMillis"])) * milliseconds,
            choose: UInt64(try XCTUnwrap(input["fetchElapsedMillis"])) * milliseconds,
            delay: try XCTUnwrap(input["delayTimeMillis"]),
            preparation: UInt64(try XCTUnwrap(input["handlerElapsedMillis"])) * milliseconds,
            shown: try XCTUnwrap(expected["presentations"] as? Int) == 1, chooses: 1)
        let scenarios = [
            Scenario(name: "expired tracking response", visit: 11 * second, choose: 11 * second, delay: 0, preparation: 0, shown: false, chooses: 0),
            Scenario(name: "exact ten-second boundary", visit: 10 * second, choose: 10 * second, delay: 0, preparation: 0, shown: true, chooses: 1),
            Scenario(name: "expired choose response", visit: 0, choose: 11 * second, delay: 0, preparation: 0, shown: false, chooses: 1),
            Scenario(name: "delay allowance", visit: 0, choose: 9 * second, delay: 2000, preparation: 0, shown: true, chooses: 1),
            Scenario(name: "exact boundary with delay", visit: 0, choose: 10 * second, delay: 2000, preparation: 0, shown: true, chooses: 1),
            Scenario(name: "expired with delay", visit: 0, choose: 10 * second + 1_000_000, delay: 2000, preparation: 0, shown: false, chooses: 1),
            Scenario(name: "preparation may finish past expiry", visit: 0, choose: 9 * second, delay: 0, preparation: 2 * second, shown: true, chooses: 1),
            Scenario(name: "preparation may finish past expiry after delay", visit: 0, choose: 9 * second, delay: 2000, preparation: 2 * second, shown: true, chooses: 1),
            Scenario(name: "negative delay is clamped to zero", visit: 0, choose: 7 * second, delay: -2000, preparation: 0, shown: true, chooses: 1),
            Scenario(name: "negative delay at nine seconds still fresh", visit: 0, choose: 9 * second, delay: -2000, preparation: 0, shown: true, chooses: 1),
            Scenario(name: "minimum delay at nine seconds still fresh", visit: 0, choose: 9 * second, delay: Int.min, preparation: 0, shown: true, chooses: 1),
            Scenario(name: "negative delay expires after ten seconds", visit: 0, choose: 11 * second, delay: -2000, preparation: 0, shown: false, chooses: 1),
            Scenario(name: "maximum delay uses capped freshness", visit: 0, choose: 0, delay: Int.max, preparation: 0, shown: false, chooses: 1, jumpAfterDelay: UInt64(Int64.max) + 11 * second),
            Scenario(name: "maximum delay within capped freshness", visit: 0, choose: 0, delay: Int.max, preparation: 0, shown: true, chooses: 1, jumpAfterDelay: UInt64(Int64.max) + 9 * second),
            Scenario(name: "user changes during preparation", visit: 0, choose: 0, delay: 0, preparation: 0, shown: false, chooses: 1, invalidation: "user"),
            Scenario(name: "screen changes during preparation", visit: 0, choose: 0, delay: 0, preparation: 0, shown: false, chooses: 2, invalidation: "screen")
        ]
        let allScenarios = scenarios + [fixtureScenario]
        let savedTimeout = GravitySDK.instance.staleContentTimeout
        defer { GravitySDK.instance.staleContentTimeout = savedTimeout }
        for event in [false, true] {
            for scenario in allScenarios {
                let clock = AutoShowClock()
                let fixture = TemporarySDKFixture(apiKey: "freshness", section: UUID().uuidString)
                let host = UIViewController()
                let window = UIWindow(frame: UIScreen.main.bounds)
                let sdk = GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
                    productViewBuilder: nil, productFilter: nil, uiSettings: nil,
                    inAppPreparation: InAppPreparation(timeout: scenario.name == "PREPARATION-014" ? Double(try XCTUnwrap(input["handlerTimeoutMillis"])) / 1000 : 5) { content, _ in
                        clock.advance(scenario.preparation)
                        if let invalidation = scenario.invalidation {
                            await MainActor.run {
                                if invalidation == "user" {
                                    GravitySDK.instance.setUser(userId: "replacement-user", sessionId: "replacement-session")
                                } else {
                                    window.rootViewController = UIViewController()
                                }
                            }
                        }
                        return content
                    }, visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("wrimp.json")),
                    presentationTiming: PresentationTiming(now: { clock.seconds }))
                fixture.initialize(sdk)
                sdk.staleContentTimeout = Double(try XCTUnwrap(input["staleContentTimeoutMillis"])) / 1000
                sdk.campaignDelayTiming = CampaignDelayTiming(now: { clock.nanoseconds }, sleep: { interval in
                    if let jump = scenario.jumpAfterDelay { clock.set(jump) }
                    else { clock.advance(interval) }
                })
                sdk.setUser(userId: "freshness-user", sessionId: "session")
                let server = try RecordingServer()
                try await server.start()
                defer { server.stop() }
                sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
                server.setResponseHandler { request in
                    if request.path == "/visit" || request.path == "/event" {
                        clock.set(scenario.visit)
                        return .init(json: ["campaigns": [["campaignId": "first", "priority": 2, "delayTime": scenario.delay],
                            ["campaignId": "second", "priority": 1]]])
                    }
                    clock.set(scenario.choose)
                    return .init(json: ["data": [["payload": [["campaignId": "first", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [[
                        "contentId": "freshness", "deliveryMethod": "modal", "contentType": "native",
                        "variables": ["elements": [["type": "text", "text": "Fresh content"]]]]]]]]]])
                }
                window.rootViewController = host
                window.makeKeyAndVisible()
                defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
                let page = PageContext(type: .other, data: [], location: "/freshness")
                let task = try XCTUnwrap(event
                    ? sdk.triggerEventTask(events: [], pageContext: page, viewController: host)
                    : sdk.trackViewTask(pageContext: page, viewController: host))
                await task.value
                if scenario.name == "PREPARATION-014" {
                    XCTAssertEqual(clock.nanoseconds, fixtureScenario.choose + UInt64(fixtureScenario.delay) * milliseconds + fixtureScenario.preparation)
                }
                XCTAssertEqual(host.presentedViewController != nil, scenario.shown, "\(event) \(scenario.name)")
                XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, scenario.chooses, "\(event) \(scenario.name)")
            }
        }
    }
    @MainActor func testRejectedCandidateWaitDoesNotAgeTheNextCandidateButFetchingStillDoes() async throws {
        let millisecond: UInt64 = 1_000_000
        for event in [false, true] {
            for preparationWait in [true, false] {
                for nextFetchMilliseconds in [100, 11_000] {
                    let clock = AutoShowClock()
                    let fixture = TemporarySDKFixture(apiKey: "fallback", section: UUID().uuidString)
                    let host = UIViewController()
                    let window = UIWindow(frame: UIScreen.main.bounds)
                    var prepared: [String] = []
                    let sdk = GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
                        productViewBuilder: nil, productFilter: nil, uiSettings: nil,
                        inAppPreparation: InAppPreparation(timeout: 20) { content, _ in
                            await MainActor.run { prepared.append(content.contentId) }
                            if content.contentId == "A" {
                                if preparationWait { clock.advance(15_000 * millisecond) }
                                return nil
                            }
                            return content
                        }, visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("wrimp.json")),
                        presentationTiming: PresentationTiming(now: { clock.seconds }))
                    fixture.initialize(sdk)
                    sdk.staleContentTimeout = 10
                    sdk.campaignDelayTiming = CampaignDelayTiming(now: { clock.nanoseconds }, sleep: { clock.advance($0) })
                    sdk.setUser(userId: "fallback-user", sessionId: "fallback-session")
                    let server = try RecordingServer(); try await server.start(); defer { server.stop() }
                    sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
                    server.setResponseHandler { request in
                        if request.path == "/visit" || request.path == "/event" {
                            return .init(json: ["campaigns": [["campaignId": "A", "priority": 2, "delayTime": preparationWait ? 200 : 15_000],
                                ["campaignId": "B", "priority": 1]]])
                        }
                        let id = ((request.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String) ?? "invalid"
                        clock.advance(UInt64(id == "A" ? 100 : nextFetchMilliseconds) * millisecond)
                        return .init(json: ["data": [["payload": [["campaignId": id, "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [[
                            "contentId": id, "deliveryMethod": "modal", "contentType": "native",
                            "variables": ["elements": [["type": "text", "text": "Candidate " + id]]]]]]]]]])
                    }
                    window.rootViewController = host; window.makeKeyAndVisible()
                    defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
                    let page = PageContext(type: .other, data: [], location: "/fallback-age")
                    let task = try XCTUnwrap(event
                        ? sdk.triggerEventTask(events: [], pageContext: page, viewController: host)
                        : sdk.trackViewTask(pageContext: page, viewController: host))
                    await task.value
                    let fresh = nextFetchMilliseconds == 100
                    let label = "event=\(event), prepWait=\(preparationWait), B fetch=\(nextFetchMilliseconds)ms"
                    XCTAssertEqual(host.presentedViewController != nil, fresh, label)
                    if fresh {
                        let modal = try XCTUnwrap(host.presentedViewController as? InAppHostingController<GravityModalContent>)
                        XCTAssertEqual(modal.rootView.content.contentId, "B", label)
                    }
                    XCTAssertEqual(prepared, fresh ? ["A", "B"] : ["A"], label)
                    let requests = server.recorded.filter { $0.path == "/choose" }
                    XCTAssertEqual(requests.compactMap { ($0.body["data"] as? [[String: Any]])?.first?["campaignId"] as? String }, ["A", "B"], label)
                }
            }
        }
    }

}

private final class AutoShowClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: UInt64 = 0
    var nanoseconds: UInt64 { lock.lock(); defer { lock.unlock() }; return time }
    var seconds: TimeInterval { Double(nanoseconds) / 1_000_000_000 }
    func set(_ value: UInt64) { lock.lock(); time = value; lock.unlock() }
    func advance(_ value: UInt64) { lock.lock(); time += value; lock.unlock() }
}
