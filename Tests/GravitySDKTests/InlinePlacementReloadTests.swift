import XCTest
import SwiftUI
import UIKit
@testable import GravitySDK

final class InlinePlacementReloadTests: XCTestCase {
    private enum Placement: CaseIterable { case uikit, swiftui, list }
    private enum Change: CaseIterable { case context, rules, selector }
    private struct Configuration {
        var selector = "old"
        var page = PageContext(type: .other, data: [], location: "/old")
        var rules: [RtRule]? = nil
        mutating func change(_ change: Change, to value: String) {
            switch change {
            case .context: page = PageContext(type: .other, data: [], location: "/" + value)
            case .selector: selector = value
            case .rules: rules = [RtRule(type: value, conditions: [])]
            }
        }
    }
    @MainActor private final class Mounted {
        let window = UIWindow(frame: UIScreen.main.bounds)
        var update: (Configuration) -> Void = { _ in }
        func close() { window.isHidden = true; window.rootViewController = nil }
    }
    @MainActor private func mount(_ placement: Placement, _ config: Configuration) -> Mounted {
        let mounted = Mounted()
        let host: UIViewController
        if placement == .swiftui {
            let hosting = UIHostingController(rootView: GravityInlineSwiftUIView(selector: config.selector, pageContext: config.page, rules: config.rules))
            mounted.update = { hosting.rootView = GravityInlineSwiftUIView(selector: $0.selector, pageContext: $0.page, rules: $0.rules) }
            host = hosting
        } else {
            host = UIViewController()
            let view: UIView
            if placement == .uikit {
                let inline = GravityInlineView(selector: config.selector, rules: config.rules)
                inline.initialize(pageContext: config.page)
                mounted.update = { inline.selector = $0.selector; inline.rules = $0.rules; inline.initialize(pageContext: $0.page) }
                view = inline
            } else {
                let inline = GravityInlineListView(groupSelector: config.selector, rules: config.rules)
                inline.initialize(pageContext: config.page)
                mounted.update = { inline.groupSelector = $0.selector; inline.rules = $0.rules; inline.initialize(pageContext: $0.page) }
                view = inline
            }
            view.frame = CGRect(x: 0, y: 100, width: 320, height: 100)
            host.view.addSubview(view)
        }
        mounted.window.rootViewController = host
        mounted.window.makeKeyAndVisible()
        return mounted
    }
    @MainActor private func eventually(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let end = Date().addingTimeInterval(3)
        while !predicate(), Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(predicate(), file: file, line: line)
    }
    private func content(height: Int, id: String = "same") -> [[String: Any]] {
        [["payload": [["campaignId": "same", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [[
            "contentId": id, "contentType": "native", "deliveryMethod": "inline", "templateSystemName": "inline-1",
            "variables": ["frameUI": ["container": ["style": ["size": ["height": height]]]], "elements": [["type": "text", "text": id]]]
        ]]]]]]
    }
    private func choose(_ server: RecordingServer) -> [RecordingServer.Request] { server.recorded.filter { $0.path == "/choose" } }

    @MainActor func testIdentityChangeReloadsFinishedUIKitSwiftUIAndListWithSameParameters() async throws {
        let savedUID = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(savedUID, forKey: "gravity_user_id") }
        for placement in Placement.allCases {
            for reset in [false, true] {
                let fixture = TemporarySDKFixture()
                let loaded = TestRequestRecorder<String>()
                let server = try RecordingServer(); try await server.start()
                let sdk = fixture.initialize(callback: {
                    if let event = $0 as? ContentLoadEvent { loaded.append(event.content.contentId) }
                }, proxyUrl: server.url)
                sdk.setUser(userId: "old", sessionId: "session")
                server.setResponseHandler { [self] request in
                    let user = request.body["user"] as? [String: Any]
                    let id = user?["custom"] as? String ?? "anonymous"
                    return .init(json: ["user": ["uid": "anonymous", "ses": "session"], "data": content(height: 80, id: id)])
                }
                let config = Configuration()
                let mounted = mount(placement, config)
                defer { mounted.close(); server.stop(); withExtendedLifetime(fixture) {} }
                await eventually { loaded.values == ["old"] }
                sdk.setUser(userId: "old", sessionId: "session")
                mounted.update(config)
                try await Task.sleep(nanoseconds: 100_000_000)
                XCTAssertEqual(choose(server).count, 1, "Same-user reuse stays cached")
                if reset { try await sdk.resetUser() }
                else { sdk.setUser(userId: "new", sessionId: "session") }
                await eventually { loaded.values == ["old", reset ? "anonymous" : "new"] }
                XCTAssertEqual(choose(server).count, 2, "\(placement), reset=\(reset)")
                mounted.update(config)
                try await Task.sleep(nanoseconds: 100_000_000)
                XCTAssertEqual(choose(server).count, 2, "New user's completed placement stays cached")
            }
        }
    }

    /// The first anonymous answer names the device; the sign-in arrives before it.
    @MainActor func testSignInDuringTheFirstAnonymousRequestKeepsTheDeviceId() async throws {
        let savedUID = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(savedUID, forKey: "gravity_user_id") }
        for placement in Placement.allCases {
            let fixture = TemporarySDKFixture()
            let loaded = TestRequestRecorder<String>()
            let server = try RecordingServer(); try await server.start()
            defer { server.stop(); withExtendedLifetime(fixture) {} }
            let sdk = fixture.initialize(callback: {
                if let event = $0 as? ContentLoadEvent { loaded.append(event.content.contentId) }
            }, proxyUrl: server.url)
            try await sdk.resetUser()
            server.setResponseHandler { [self] request in
                let id = (request.body["user"] as? [String: Any])?["custom"] as? String
                return .init(json: ["user": ["uid": "device", "ses": "session"], "data": content(height: 80, id: id ?? "anonymous")],
                             delay: id == nil ? 0.4 : 0)
            }
            let mounted = mount(placement, Configuration())
            defer { mounted.close() }
            await eventually { choose(server).count == 1 }
            sdk.setUser(userId: "new", sessionId: "session")
            await eventually { !loaded.values.isEmpty }
            XCTAssertEqual(loaded.values, ["new"], "\(placement)")
            let uid = await sdk.getUserId()
            XCTAssertEqual(uid, "device", "\(placement)")
            XCTAssertEqual(choose(server).count, 2, "\(placement)")
        }
    }

    /// Another request names the device: the waiting one of the previous user is not sent.
    @MainActor func testSignInWhileAViewOpensTheSessionRequestsOnlyForTheNewUser() async throws {
        let savedUID = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(savedUID, forKey: "gravity_user_id") }
        for placement in Placement.allCases {
            let fixture = TemporarySDKFixture()
            let loaded = TestRequestRecorder<String>()
            let server = try RecordingServer(); try await server.start()
            defer { server.stop(); withExtendedLifetime(fixture) {} }
            let sdk = fixture.initialize(callback: {
                if let event = $0 as? ContentLoadEvent { loaded.append(event.content.contentId) }
            }, proxyUrl: server.url)
            try await sdk.resetUser()
            server.setResponseHandler { [self] request in
                let id = (request.body["user"] as? [String: Any])?["custom"] as? String
                return .init(json: ["user": ["uid": "device", "ses": "session"], "campaigns": [[String: Any]](),
                                    "data": content(height: 80, id: id ?? "anonymous")],
                             delay: request.path == "/visit" ? 0.4 : 0)
            }
            let view = Task { try await sdk.trackViewNoShow(pageContext: PageContext(type: .other, data: [], location: "/view")) }
            await eventually { server.recorded.contains { $0.path == "/visit" } }
            let mounted = mount(placement, Configuration())
            defer { mounted.close() }
            await eventually { sdk.inlineSessions.parkedRequestCount == 1 }
            sdk.setUser(userId: "new", sessionId: "session")
            await eventually { !loaded.values.isEmpty }
            _ = try? await view.value
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(loaded.values, ["new"], "\(placement)")
            XCTAssertEqual(choose(server).count, 1, "\(placement)")
            let uid = await sdk.getUserId()
            XCTAssertEqual(uid, "device", "\(placement)")
        }
    }

    @MainActor func testNewSessionOfSameUserKeepsEveryMountedPlacement() async throws {
        let savedUID = UserDefaults.standard.string(forKey: "gravity_user_id")
        defer { UserDefaults.standard.set(savedUID, forKey: "gravity_user_id") }
        for placement in Placement.allCases {
            let fixture = TemporarySDKFixture()
            let server = try RecordingServer(); try await server.start()
            defer { server.stop(); withExtendedLifetime(fixture) {} }
            var loads = 0, impressions = 0
            let callback: GravityEventCallback = {
                if $0 is ContentLoadEvent { loads += 1 }
                if $0 is ContentImpressionEvent { impressions += 1 }
            }
            fixture.initialize(callback: callback, proxyUrl: server.url).setUser(userId: "old", sessionId: "first")
            server.setResponseHandler { [self] _ in .init(json: ["user": ["uid": "device", "ses": "session"], "data": content(height: 80)]) }
            let config = Configuration()
            let mounted = mount(placement, config); defer { mounted.close() }
            await eventually { loads == 1 }
            try await Task.sleep(nanoseconds: 100_000_000)
            let originalImpressions = impressions
            GravitySDK.instance.setUser(userId: "old", sessionId: "second")
            mounted.update(config)
            try await Task.sleep(nanoseconds: 100_000_000)
            let sdk = fixture.initialize(callback: callback, proxyUrl: server.url)
            try await Task.sleep(nanoseconds: 100_000_000)
            sdk.setUser(userId: "old", sessionId: "third")
            mounted.update(config)
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(choose(server).count, 1, "\(placement)")
            XCTAssertEqual(loads, 1, "\(placement)")
            XCTAssertEqual(impressions, originalImpressions, "\(placement)")
            let next = fixture.initialize(callback: callback, proxyUrl: server.url)
            next.setUser(userId: "new", sessionId: "third")
            await eventually { loads == 2 }
            XCTAssertEqual(choose(server).count, 2, "A new user reloads once: \(placement)")
        }
    }

    private final class CountingBuilder: ProductViewBuilder {
        var builds = 0
        func build(slot: Slot, content: CampaignContent, campaign: Campaign) -> AnyView {
            builds += 1
            return AnyView(Color.red.frame(width: 80, height: 80))
        }
    }

    @MainActor func testParentUpdatesDoNotRebuildProductCards() async throws {
        for container in ["row", "grid"] {
            for placement in [Placement.uikit, .swiftui] {
                let fixture = TemporarySDKFixture()
                let server = try RecordingServer(); try await server.start()
                defer { server.stop(); withExtendedLifetime(fixture) {} }
                let builder = CountingBuilder()
                let sdk = GravitySDK(apiKey: "test", section: "test", gravityEventCallback: nil, productViewBuilder: builder,
                    productFilter: nil, uiSettings: nil, visibleImpressionStore: VisibleImpressionStore(
                        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)))
                sdk.proxyUrl = server.url
                fixture.initialize(sdk)
                let slots: [[String: Any]] = (0..<4).map { ["item": [:], "strId": $0, "slotId": String($0), "fallback": false] }
                server.setResponseHandler { _ in .init(json: ["data": [["payload": [["campaignId": "c", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [[
                    "contentId": "products", "deliveryMethod": "inline", "contentType": "native",
                    "variables": ["frameUI": ["container": ["style": ["size": ["height": 300]]]],
                                  "elements": [["type": "products-container", "style": ["productContainerType": container]]]],
                    "products": ["strategyId": "s", "fallback": false, "slots": slots]
                ]]]]]]]) }
                let config = Configuration()
                let mounted = mount(placement, config); defer { mounted.close() }
                await eventually { builder.builds > 0 }
                try await Task.sleep(nanoseconds: 300_000_000)
                let builds = builder.builds
                for _ in 0..<10 {
                    mounted.update(config)
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
                XCTAssertEqual(builder.builds, builds, "\(container) \(placement)")
            }
        }
    }

    @MainActor func testIdenticalInitializeKeepsEveryMountedPlacement() async throws {
        for placement in Placement.allCases {
            let fixture = TemporarySDKFixture()
            let server = try RecordingServer(); try await server.start()
            defer { server.stop(); withExtendedLifetime(fixture) {} }
            var loads = 0, impressions = 0
            let callback: GravityEventCallback = {
                if $0 is ContentLoadEvent { loads += 1 }
                if $0 is ContentImpressionEvent { impressions += 1 }
            }
            _ = fixture.initialize(callback: callback, proxyUrl: server.url)
            server.setResponseHandler { [self] _ in .init(json: ["user": ["uid": "device", "ses": "session"], "data": content(height: 80)]) }
            let config = Configuration()
            let mounted = mount(placement, config); defer { mounted.close() }
            await eventually { loads == 1 }
            try await Task.sleep(nanoseconds: 100_000_000)
            let originalImpressions = impressions
            _ = fixture.initialize(callback: callback, proxyUrl: server.url)
            mounted.update(config)
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(choose(server).count, 1, "\(placement)")
            XCTAssertEqual(loads, 1, "\(placement)")
            XCTAssertEqual(impressions, originalImpressions, "\(placement)")
        }
    }

    @MainActor func testNewContextReloadsOnceAndRenewsSingleImpression() async throws {
        for placement in Placement.allCases {
            for change in [Change.context] {
                let fixture = TemporarySDKFixture()
                var impressions = 0
                let sdk = fixture.initialize { event in if event is ContentImpressionEvent { impressions += 1 } }
                let server = try RecordingServer(); try await server.start()
                defer { server.stop() }
                sdk.setUser(userId: "inline-owner", sessionId: "inline-session")
                sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
                server.setResponseHandler { [self] _ in .init(json: ["data": content(height: 80)]) }
                var config = Configuration()
                let mounted = mount(placement, config); defer { mounted.close() }
                await eventually { self.choose(server).count == 1 }
                try await Task.sleep(nanoseconds: 150_000_000)
                if placement != .list { await eventually { impressions == 1 } }
                mounted.update(config)
                try await Task.sleep(nanoseconds: 100_000_000)
                XCTAssertEqual(choose(server).count, 1, "equal \(placement) \(change)")
                config.change(change, to: "new")
                mounted.update(config)
                await eventually { self.choose(server).count == 2 }
                if placement != .list { await eventually { impressions == 2 } }
                mounted.update(config)
                try await Task.sleep(nanoseconds: 100_000_000)
                let requests = choose(server)
                XCTAssertEqual(requests.count, 2, "\(placement) \(change)")
                if change == .context {
                    XCTAssertEqual(requests.compactMap { ($0.body["ctx"] as? [String: Any])?["location"] as? String }, ["/old", "/new"])
                }
                if change == .selector {
                    let key = placement == .list ? "group" : "selector"
                    XCTAssertEqual(requests.compactMap { ($0.body["data"] as? [[String: Any]])?.first?[key] as? String }, ["old", "new"])
                }
                XCTAssertEqual(impressions, placement == .list ? 0 : 2)
            }
        }
    }

    @MainActor func testContextChangeRemovesOldPendingBatchItemBeforeDispatch() async throws {
        for placement: Placement in [.uikit, .swiftui] {
            let fixture = TemporarySDKFixture()
            let clock = BatchClock()
            let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
            let sdk = fixture.initialize(repository: repo)
            sdk.setUser(userId: "inline-owner", sessionId: "inline-session")
            let server = try RecordingServer(); try await server.start()
            defer { server.stop(); withExtendedLifetime(fixture) {} }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            var config = Configuration()
            let mounted = mount(placement, config); defer { mounted.close() }
            try await awaitChooseWaiters(repo, 1)
            config.change(.context, to: "new")
            mounted.update(config)
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(repo.pendingChooseWaiterCount, 1)
            clock.advance(10)
            let requests = await server.waitFor(1, timeout: 2)
            XCTAssertEqual(requests.count, 1)
            XCTAssertEqual((requests.first?.body["ctx"] as? [String: Any])?["location"] as? String, "/new")
            XCTAssertEqual((requests.first?.body["data"] as? [[String: Any]])?.count, 1)
        }
    }

    @MainActor func testNewContextDoesNotWaitForOrPublishOldResponse() async throws {
        for placement in Placement.allCases {
            let fixture = TemporarySDKFixture()
            var impressions = 0, loads = 0
            let sdk = fixture.initialize { event in
                if event is ContentImpressionEvent { impressions += 1 }
                if event is ContentLoadEvent { loads += 1 }
            }
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            sdk.setUser(userId: "inline-owner", sessionId: "inline-session")
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            server.setResponseHandler { [self] _ in .init(json: ["data": content(height: 80)]) }
            server.holdNextResponse()
            var config = Configuration()
            let mounted = mount(placement, config); defer { mounted.close() }
            await eventually { self.choose(server).count == 1 }
            config.change(.context, to: "new")
            mounted.update(config)
            await eventually { self.choose(server).count == 2 }
            if placement != .list { await eventually { impressions == 1 } }
            server.releaseHeldResponses()
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertEqual(loads, 1, "cancelled old answers emit no load callback")
            XCTAssertEqual(choose(server).count, 2, "late answer must not retry \(placement)")
            XCTAssertEqual(impressions, placement == .list ? 0 : 1, "late answer must not mount stale content")
        }
    }
}
