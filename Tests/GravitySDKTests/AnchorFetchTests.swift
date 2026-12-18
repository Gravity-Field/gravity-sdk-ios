import XCTest
import UIKit
@testable import GravitySDK

final class AnchorFetchTests: XCTestCase {
    @MainActor private func host(selector: String) -> (UIWindow, UIViewController, GravityAnchorView) {
        let controller = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let anchor = GravityAnchorView(selector: selector)
        anchor.frame = CGRect(x: 50, y: 150, width: 100, height: 44)
        controller.view.addSubview(anchor)
        return (window, controller, anchor)
    }
    private func user(_ request: RecordingServer.Request) -> String? {
        (request.body["user"] as? [String: Any])?["custom"] as? String
    }

    @MainActor func testAnchorWireCarriesOptionsLatestContextAndAllowsNonTooltipDelivery() async throws {
        for delivery in ["modal", "snackbar"] {
            let fixture = TemporarySDKFixture(apiKey: delivery, section: delivery)
            let prepared = BatchRecord<String>()
            let loaded = expectation(description: delivery + " emits no anchor load callback")
            loaded.isInverted = true
            let sdk = GravitySDK(apiKey: delivery, section: delivery, gravityEventCallback: { event in
                if event is ContentLoadEvent { loaded.fulfill() }
            }, productViewBuilder: nil, productFilter: nil, uiSettings: nil,
                inAppPreparation: InAppPreparation { content, _ in prepared.append(content.contentId); return nil },
                visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json")))
            GravitySDK.initialize(sdk)
            let server = try RecordingServer()
            try await server.start()
            defer { server.stop() }
            sdk.setOptions(options: Options(isReturnCounter: true),
                contentSettings: ContentSettings(skusOnly: true, fields: ["sku", "price"]), proxyUrl: server.url)
            sdk.setUser(userId: "anchor-wire", sessionId: "anchor-session")
            let selector = "007-" + UUID().uuidString
            let content: [String: Any] = ["contentId": delivery, "contentType": "text", "deliveryMethod": delivery,
                "templateSystemName": "snackbar-1",
                "variables": ["frameUI": ["container": [:]], "elements": [["type": "text", "text": "Eligible anchor content"]]]]
            server.reset(content: [["selector": selector, "payload": [["campaignId": UUID().uuidString,
                "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [content]]]]])
            let (window, controller, anchor) = host(selector: selector)
            defer { window.isHidden = true; window.rootViewController = nil }
            // Non-tooltip responses also remain eligible without a registered target.
            anchor.removeFromSuperview()
            let context = delivery == "modal" ? nil : PageContext(type: .other, data: [], location: "/anchor-latest")
            await sdk.fetchAnchorContent(selector: selector, pageContext: context, viewController: controller)
            await fulfillment(of: [loaded], timeout: 0.05)
            XCTAssertEqual(prepared.values, [delivery])
            let requests = server.recorded.filter { $0.path.hasSuffix("/choose") }
            XCTAssertEqual(requests.count, 1)
            let request = try XCTUnwrap(requests.first)
            let item = try XCTUnwrap((request.body["data"] as? [[String: Any]])?.first)
            XCTAssertEqual(item["selector"] as? String, selector)
            XCTAssertEqual((item["option"] as? [String: Any])?["fields"] as? [String], ["sku", "price"])
            XCTAssertEqual((item["option"] as? [String: Any])?["skusOnly"] as? Bool, true)
            XCTAssertEqual((request.body["options"] as? [String: Any])?["isReturnCounter"] as? Bool, true)
            XCTAssertEqual(user(request), "anchor-wire")
            XCTAssertEqual((request.body["user"] as? [String: Any])?["ses"] as? String, "anchor-session")
            XCTAssertEqual((request.body["ctx"] as? [String: Any])?["type"] as? String, "OTHER")
            XCTAssertEqual((request.body["ctx"] as? [String: Any])?["data"] as? [String], [])
            XCTAssertEqual((request.body["ctx"] as? [String: Any])?["location"] as? String, context?.location ?? "")
            XCTAssertNil(controller.presentedViewController)
        }
    }

    @MainActor func testChoose047PendingAnchorIsRemovedAndFetchesOnlyLatestIdentity() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture(apiKey: "anchor-047", section: "anchor-047")
        let sdk = fixture.initialize(repository: repo)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "old", sessionId: "old-session")
        let selector = UUID().uuidString
        let (window, controller, anchor) = host(selector: selector)
        defer { window.isHidden = true; window.rootViewController = nil }
        let first = expectation(description: "old anchor queued")
        clock.onSchedule = { first.fulfill() }
        let task = Task { await sdk.fetchAnchorContent(selector: selector, viewController: controller) }
        defer { task.cancel() }
        await fulfillment(of: [first], timeout: 3)
        XCTAssertEqual(repo.pendingChooseWaiterCount, 1)
        let latest = expectation(description: "latest anchor queued")
        let latestWasQueued = BatchRecord<Bool>()
        clock.onSchedule = { latestWasQueued.append(true); latest.fulfill() }
        sdk.setUser(userId: "intermediate", sessionId: "intermediate-session")
        sdk.setUser(userId: "latest", sessionId: "latest-session")
        await fulfillment(of: [latest], timeout: 3)
        guard !latestWasQueued.values.isEmpty else { return }
        XCTAssertEqual(repo.pendingChooseWaiterCount, 1)
        clock.advance(10)
        await task.value
        XCTAssertEqual(server.recorded.filter { $0.path.hasSuffix("/choose") }.count, 1)
        XCTAssertEqual(server.recorded.compactMap(user), ["latest"])
        XCTAssertNil(controller.presentedViewController)
        XCTAssertFalse(try XCTUnwrap(anchor.anchorRegistration).inFlight)
    }

    @MainActor func testChoose047IndependentOldWaiterSurvivesAnchorInvalidation() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture(apiKey: "anchor-independent", section: "anchor-independent")
        let sdk = fixture.initialize(repository: repo)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "old", sessionId: "old-session")
        let selector = UUID().uuidString
        let context = PageContext(type: .other, data: [], location: "")
        let (window, controller, _) = host(selector: selector)
        defer { window.isHidden = true; window.rootViewController = nil }
        let independent = Task { await sdk.getContentBySelector(selector: selector, pageContext: context) }
        let anchor = Task { await sdk.fetchAnchorContent(selector: selector, pageContext: context, viewController: controller) }
        try await awaitChooseWaiters(repo, 2)
        sdk.setUser(userId: "new", sessionId: "new-session")
        // The independent old waiter keeps the existing flush timer alive.
        // Wait on waiter registration rather than expecting a second timer.
        try await awaitChooseWaiters(repo, 2)
        XCTAssertEqual(repo.pendingChooseWaiterCount, 2)
        clock.advance(10)
        await anchor.value
        let stalePublic = await independent.value
        XCTAssertNil(stalePublic)
        let requests = server.recorded.filter { $0.path.hasSuffix("/choose") }
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(Set(requests.compactMap(user)), Set(["old", "new"]))
    }

    @MainActor func testScreenLossAndIdentityChangeDoNotRefetchPendingAnchor() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture(apiKey: "anchor-lost", section: "anchor-lost")
        let sdk = fixture.initialize(repository: repo)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "old", sessionId: "old-session")
        let selector = UUID().uuidString
        let (window, controller, anchor) = host(selector: selector)
        defer { window.isHidden = true; window.rootViewController = nil }
        let queued = expectation(description: "old queued")
        clock.onSchedule = { queued.fulfill() }
        let task = Task { await sdk.fetchAnchorContent(selector: selector, viewController: controller) }
        await fulfillment(of: [queued], timeout: 3)
        clock.onSchedule = nil
        anchor.removeFromSuperview()
        sdk.setUser(userId: "new", sessionId: "new-session")
        await task.value
        clock.advance(10)
        XCTAssertTrue(server.recorded.isEmpty)
        XCTAssertEqual(repo.pendingChooseWaiterCount, 0)
    }

    @MainActor func testCompletedReadyRegistrationDoesNotRefetchAfterReadyOrRemount() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize(repository: repo)
        let server = try RecordingServer(); try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "once", sessionId: "once")
        let (window, controller, anchor) = host(selector: "once")
        defer { window.isHidden = true; window.rootViewController = nil }
        anchor.onReady()
        try await awaitChooseWaiters(repo, 1)
        clock.advance(10)
        _ = await server.waitFor(1)
        let registration = try XCTUnwrap(anchor.anchorRegistration)
        let completed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !registration.inFlight }, object: nil)
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertTrue(registration.hasFetched)
        let unexpected = expectation(description: "no new choose schedule for completed ready registration")
        unexpected.isInverted = true
        clock.onSchedule = { unexpected.fulfill() }
        for _ in 0..<4 { anchor.onReady(); anchor.setNeedsLayout(); anchor.layoutIfNeeded() }
        anchor.removeFromSuperview(); controller.view.addSubview(anchor)
        anchor.onReady(); window.layoutIfNeeded()
        await fulfillment(of: [unexpected], timeout: 0.15)
        clock.advance(10)
        XCTAssertEqual(repo.pendingChooseWaiterCount, 0)
        XCTAssertEqual(server.recorded.filter { $0.path.hasSuffix("/choose") }.count, 1)
        XCTAssertTrue(anchor.anchorRegistration === registration)
    }

    @MainActor func testCompletedReadyAnchorRefetchesOnceForReplacementIdentity() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture(apiKey: "anchor-completed", section: "anchor-completed")
        let sdk = fixture.initialize(repository: repo)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "old", sessionId: "old-session")
        let selector = UUID().uuidString
        let (window, controller, anchor) = host(selector: selector)
        defer { window.isHidden = true; window.rootViewController = nil }
        // Completing an explicit fetch establishes the previous once state.
        let firstTask = Task { await sdk.fetchAnchorContent(selector: selector, viewController: controller) }
        try await awaitChooseWaiters(repo, 1)
        clock.advance(10)
        await firstTask.value
        let registration = try XCTUnwrap(anchor.anchorRegistration)
        registration.isReady = true
        XCTAssertTrue(registration.hasFetched)
        XCTAssertFalse(registration.inFlight)
        let queued = expectation(description: "replacement identity queued")
        clock.onSchedule = { queued.fulfill() }
        sdk.setUser(userId: "new", sessionId: "new-session")
        await fulfillment(of: [queued], timeout: 3)
        clock.onSchedule = nil
        sdk.setUser(userId: "new", sessionId: "new-session")
        XCTAssertEqual(repo.pendingChooseWaiterCount, 1)
        clock.advance(10)
        _ = await server.waitFor(2)
        XCTAssertEqual(server.recorded.compactMap(user), ["old", "new"])
    }
    @MainActor func testReadyAnchorPendingAtSdkReplacementFetchesOnceFromNewInstance() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture(apiKey: "anchor-reinit", section: "anchor-reinit")
        let firstSdk = fixture.initialize(repository: repo)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        firstSdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        firstSdk.setUser(userId: "old", sessionId: "old-session")
        let selector = UUID().uuidString
        let (window, _, anchor) = host(selector: selector)
        defer { window.isHidden = true; window.rootViewController = nil }
        let firstQueued = expectation(description: "old automatic ready fetch queued")
        clock.onSchedule = { firstQueued.fulfill() }
        anchor.onReady()
        await fulfillment(of: [firstQueued], timeout: 3)
        let newQueued = expectation(description: "new SDK automatic ready fetch queued")
        clock.onSchedule = { newQueued.fulfill() }
        let next = fixture.initialize(repository: repo)
        next.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        next.setUser(userId: "new", sessionId: "new-session")
        await fulfillment(of: [newQueued], timeout: 3)
        clock.onSchedule = nil
        XCTAssertEqual(repo.pendingChooseWaiterCount, 1)
        clock.advance(10)
        _ = await server.waitFor(1)
        XCTAssertEqual(server.recorded.compactMap(user), ["new"])
    }

    @MainActor func testPendingAutomaticFetchDoesNotRetainDisposedHost() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture(apiKey: "anchor-retention", section: "anchor-retention")
        let sdk = fixture.initialize(repository: repo)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "retention", sessionId: "retention-session")
        let selector = UUID().uuidString
        let removed = expectation(description: "host deinitialized during pending choose")
        var controller: AnchorLifetimeHost? = autoreleasepool { AnchorLifetimeHost(removed: { removed.fulfill() }) }
        var window: UIWindow? = autoreleasepool { UIWindow(frame: UIScreen.main.bounds) }
        window?.rootViewController = controller
        window?.makeKeyAndVisible()
        var anchor: GravityAnchorView? = autoreleasepool { GravityAnchorView(selector: selector) }
        anchor?.frame = CGRect(x: 50, y: 150, width: 100, height: 44)
        controller?.view.addSubview(anchor!)
        weak var weakController = controller
        let queued = expectation(description: "automatic choose pending")
        clock.onSchedule = { queued.fulfill() }
        anchor?.onReady()
        await fulfillment(of: [queued], timeout: 3)
        clock.onSchedule = nil
        window?.isHidden = true
        window?.rootViewController = nil
        anchor?.removeFromSuperview()
        anchor = nil
        controller = nil
        window = nil
        await fulfillment(of: [removed], timeout: 3)
        XCTAssertNil(weakController)
        clock.advance(10)
        _ = await server.waitFor(1)
        XCTAssertNil(GravityAnchorRegistry.registration(selector: selector))
    }

    @MainActor func testOldInFlightHttpFailureRefetchesWithoutCurrentUserError() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture(apiKey: "anchor-old-error", section: "anchor-old-error")
        let sdk = fixture.initialize(repository: repo)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "old", sessionId: "old-session")
        let errors = BatchRecord<String>()
        sdk.setLogListener { _, message in errors.append(message) }
        let selector = UUID().uuidString
        let (window, controller, _) = host(selector: selector)
        defer { window.isHidden = true; window.rootViewController = nil }
        let task = Task { await sdk.fetchAnchorContent(selector: selector, viewController: controller) }
        try await awaitChooseWaiters(repo, 1)
        server.holdNextResponse(statusCode: 500)
        clock.advance(10)
        _ = await server.waitFor(1)
        let queued = expectation(description: "latest queued after old in-flight invalidation")
        clock.onSchedule = { queued.fulfill() }
        sdk.setUser(userId: "new", sessionId: "new-session")
        await fulfillment(of: [queued], timeout: 3)
        clock.onSchedule = nil
        server.releaseHeldResponses()
        clock.advance(10)
        await task.value
        XCTAssertEqual(server.recorded.filter { $0.path.hasSuffix("/choose") }.compactMap(user), ["old", "new"])
        XCTAssertFalse(errors.values.contains { $0.contains("choose failed") }, errors.values.joined(separator: "\n"))
        XCTAssertFalse(server.recorded.contains { $0.path.hasSuffix("/error") || $0.path.hasSuffix("/report") })
    }

    @MainActor func testEmptyTooltipContainersRejectBeforeMeasurementAndReleaseReservation() async throws {
        for type in ["productsContainer", "itemsContainer"] {
            let fixture = TemporarySDKFixture(apiKey: type, section: type)
            let loaded = expectation(description: type + " emits no anchor load callback")
            loaded.isInverted = true
            let sdk = fixture.initialize(callback: { event in if event is ContentLoadEvent { loaded.fulfill() } })
            let server = try RecordingServer()
            try await server.start()
            defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            sdk.setUser(userId: type, sessionId: type)
            let selector = UUID().uuidString, campaign = UUID().uuidString
            let root: [String: Any] = ["contentId": "empty", "contentType": "text", "deliveryMethod": "tooltip", "variables": [
                "frameUI": ["container": [:]], "elements": [["type": type]]]]
            server.reset(content: [["selector": selector, "payload": [["campaignId": campaign, "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [root]]]]])
            let controller = UIViewController(), window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            let anchor = MeasuringAnchorView(selector: selector)
            anchor.frame = CGRect(x: 100, y: 200, width: 100, height: 44)
            controller.view.addSubview(anchor)
            await sdk.fetchAnchorContent(selector: selector, viewController: controller)
            await fulfillment(of: [loaded], timeout: 0.05)
            XCTAssertFalse(window.subviews.contains { $0.accessibilityIdentifier == "gravity.tooltip" }, type)
            let reservation = try XCTUnwrap(sdk.presentationGate.reserve(campaignId: campaign, request: sdk.presentationGate.passiveRequest()), type)
            sdk.presentationGate.cancel(reservation)
        }
    }

    @MainActor func testZeroSizeAnchorRejectsWithoutSchedulingAndCanBeReplaced() async throws {
        let fixture = TemporarySDKFixture(apiKey: "zero", section: "zero")
        let sdk = fixture.initialize()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let controller = UIViewController(), window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let target = GravityAnchorView(selector: UUID().uuidString)
        controller.view.addSubview(target)
        let old = try XCTUnwrap(target.anchorRegistration)
        await sdk.fetchAnchorContent(selector: target.selector, viewController: controller)
        target.selector = UUID().uuidString
        XCTAssertTrue(old.isDisposed)
        XCTAssertFalse(window.subviews.contains { $0.accessibilityIdentifier == "gravity.tooltip" })
    }

    @MainActor func testItemsWithoutCardRejectBeforeMeasurementAndReleaseReservation() async throws {
        let fixture = TemporarySDKFixture(apiKey: "missing-card", section: "missing-card")
        let loaded = expectation(description: "missing-card emits no anchor load callback")
        loaded.isInverted = true
        let impressions = BatchRecord<String>()
        let sdk = fixture.initialize(callback: { event in
            if event is ContentLoadEvent { loaded.fulfill() }
            if event is ContentImpressionEvent { impressions.append("impression") }
        })
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "missing-card", sessionId: "missing-card")
        let selector = UUID().uuidString, campaign = UUID().uuidString
        let root: [String: Any] = ["contentId": "missing-card", "contentType": "text", "deliveryMethod": "tooltip",
            "items": [["id": "valid-item", "values": ["title": "Item title"]]],
            "variables": ["frameUI": ["container": [:]], "elements": [["type": "itemsContainer"]]]]
        server.reset(content: [["selector": selector, "payload": [["campaignId": campaign,
            "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [root]]]]])
        let (window, controller, anchor) = host(selector: selector)
        defer { window.isHidden = true; window.rootViewController = nil }
        XCTAssertNotNil(anchor.anchorRegistration)
        await sdk.fetchAnchorContent(selector: selector, viewController: controller)
        await fulfillment(of: [loaded], timeout: 0.05)
        XCTAssertFalse(window.subviews.contains { $0.accessibilityIdentifier == "gravity.tooltip" })
        XCTAssertTrue(impressions.values.isEmpty)
        let reservation = try XCTUnwrap(sdk.presentationGate.reserve(campaignId: campaign, request: sdk.presentationGate.passiveRequest()))
        sdk.presentationGate.cancel(reservation)
    }

    @MainActor func testConcurrentTrackViewOnSameHostDoesNotInvalidateAnchorChooseOrPreparation() async throws {
        for phase in ["choose_pending", "preparation_pending"] {
            let clock = BatchClock(), resume = BatchSignal()
            let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
            let fixture = TemporarySDKFixture(apiKey: phase, section: phase)
            let prepared = expectation(description: phase + " preparation entered")
            let appeared = expectation(description: phase + " attached impression")
            let store = VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json"))
            let sdk = GravitySDK(apiKey: phase, section: phase, gravityEventCallback: { event in
                if event is ContentImpressionEvent { appeared.fulfill() }
            }, productViewBuilder: nil, productFilter: nil, uiSettings: nil,
                inAppPreparation: InAppPreparation { content, _ in prepared.fulfill(); await resume.wait(); return content },
                visibleImpressionStore: store, repository: repo)
            GravitySDK.initialize(sdk)
            let server = try RecordingServer()
            try await server.start()
            defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            sdk.setUser(userId: phase, sessionId: phase)
            let selector = UUID().uuidString, campaign = UUID().uuidString
            let root: [String: Any] = ["contentId": "concurrent", "contentType": "text", "deliveryMethod": "tooltip", "variables": [
                "frameUI": ["container": [:]], "elements": [["type": "text", "text": "Still current on the same host"]]]]
            server.reset(content: [["selector": selector, "payload": [["campaignId": campaign, "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [root]]]]])
            let (window, controller, _) = host(selector: selector)
            defer { window.isHidden = true; window.rootViewController = nil }
            if phase == "choose_pending" { await resume.open() }
            let anchor = Task { await sdk.fetchAnchorContent(selector: selector, viewController: controller) }
            try await awaitChooseWaiters(repo, 1)
            if phase == "preparation_pending" {
                clock.advance(10)
                await fulfillment(of: [prepared], timeout: 3)
            }
            let automatic = try XCTUnwrap(sdk.trackViewTask(pageContext: PageContext(type: .other, data: [], location: "/same-host"), viewController: controller))
            await automatic.value
            if phase == "choose_pending" { clock.advance(10) }
            else { await resume.open() }
            await anchor.value
            await fulfillment(of: [appeared] + (phase == "choose_pending" ? [prepared] : []), timeout: 3)
            XCTAssertEqual(server.recorded.filter { $0.path.hasSuffix("/visit") }.count, 1, phase)
            XCTAssertEqual(server.recorded.filter { $0.path.hasSuffix("/choose") }.count, 1, phase)
            XCTAssertTrue(window.subviews.contains { $0.accessibilityIdentifier == "gravity.tooltip" }, phase)
            await withCheckedContinuation { continuation in sdk.dismissInApp(contentId: "concurrent") { _ in continuation.resume() } }
        }
    }

    @MainActor func testDetachedSurvivingReadyAnchorFetchesNewIdentityOnReattachment() async throws {
        let clock = BatchClock()
        let repo = GravityRepository(urlSession: .shared, batchSchedule: clock.schedule)
        let fixture = TemporarySDKFixture(apiKey: "anchor-detached", section: "anchor-detached")
        let sdk = fixture.initialize(repository: repo)
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "old", sessionId: "old-session")
        let selector = UUID().uuidString
        let (window, controller, anchor) = host(selector: selector)
        defer { window.isHidden = true; window.rootViewController = nil }
        let initial = Task { await sdk.fetchAnchorContent(selector: selector, viewController: controller) }
        try await awaitChooseWaiters(repo, 1)
        clock.advance(10)
        await initial.value
        let registration = try XCTUnwrap(anchor.anchorRegistration)
        registration.isReady = true
        XCTAssertTrue(registration.hasFetched)
        anchor.removeFromSuperview()
        sdk.setUser(userId: "new", sessionId: "new-session")
        let queued = expectation(description: "reattached ready anchor fetches latest identity")
        let wasQueued = BatchRecord<Bool>()
        clock.onSchedule = { wasQueued.append(true); queued.fulfill() }
        controller.view.addSubview(anchor)
        XCTAssertFalse(registration.hasFetched)
        await fulfillment(of: [queued], timeout: 3)
        clock.onSchedule = nil
        guard !wasQueued.values.isEmpty else { return }
        XCTAssertTrue(anchor.anchorRegistration === registration)
        clock.advance(10)
        _ = await server.waitFor(2)
        XCTAssertEqual(server.recorded.compactMap(user), ["old", "new"])
    }

    @MainActor func testSlowRestoredWrimpIsLoadedBeforeAnchorReservationDecision() async throws {
        let fixture = TemporarySDKFixture(apiKey: "anchor-slow", section: "anchor-slow")
        let file = fixture.root.appendingPathComponent("visible.json")
        let scope = String(decoding: try JSONEncoder().encode(["anchor-slow", "owner", ""]), as: UTF8.self)
        try VisibleImpressionStore(fileURL: file).insert(.init(id: UUID(), scope: scope, campaignId: "protected", contentId: "old", urls: ["original-url"]))
        let io = DispatchQueue(label: "test.anchor-slow-store")
        io.suspend()
        var suspended = true
        defer { if suspended { io.resume() } }
        let store = VisibleImpressionStore(fileURL: file, loadsAsynchronously: true, ioQueue: io)
        let loaded = expectation(description: "anchor fetch emits no load callback")
        loaded.isInverted = true
        let prepared = BatchRecord<String>()
        let sdk = GravitySDK(apiKey: "anchor-slow", section: "anchor-slow", gravityEventCallback: { event in
            if event is ContentLoadEvent { loaded.fulfill() }
        }, productViewBuilder: nil, productFilter: nil, uiSettings: nil,
            inAppPreparation: InAppPreparation { content, _ in prepared.append(content.contentId); return content }, visibleImpressionStore: store)
        await sdk.visibleImpressionDelivery.stop()
        GravitySDK.initialize(sdk)
        sdk.setUser(userId: "owner", sessionId: "owner-session")
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let selector = UUID().uuidString
        let content: [String: Any] = ["contentId": "new", "contentType": "text", "deliveryMethod": "tooltip", "variables": ["frameUI": ["container": [:]], "elements": [["type": "text", "text": "Protected tooltip"]]]]
        server.reset(content: [["selector": selector, "payload": [["campaignId": "protected", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [content]]]]])
        let (window, controller, _) = host(selector: selector)
        defer { window.isHidden = true; window.rootViewController = nil }
        let earlyDecision = expectation(description: "no anchor gate decision before restored store loads")
        earlyDecision.isInverted = true
        let protects = sdk.presentationGate.deliveryPending
        sdk.presentationGate.deliveryPending = { campaign in earlyDecision.fulfill(); return protects(campaign) }
        let task = Task { await sdk.fetchAnchorContent(selector: selector, viewController: controller) }
        _ = await server.waitFor(1)
        await fulfillment(of: [loaded], timeout: 0.05)
        await fulfillment(of: [earlyDecision], timeout: 0.1)
        XCTAssertTrue(prepared.values.isEmpty)
        sdk.presentationGate.scoped { sdk.presentationGate.deliveryPending = protects }
        io.resume()
        suspended = false
        await task.value
        XCTAssertTrue(prepared.values.isEmpty)
        XCTAssertFalse(window.subviews.contains { $0.accessibilityIdentifier == "gravity.tooltip" })
        XCTAssertTrue(store.protects(scope: scope, campaignId: "protected"))
    }

    @MainActor func testFailedAndCancelledDifferentCampaignKeepOldTooltipThenValidReplacementClosesOnce() async throws {
        let fixture = TemporarySDKFixture(apiKey: "anchor-replacement", section: "anchor-replacement")
        let store = VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json"))
        let firstAppeared = expectation(description: "first tooltip attached")
        let secondAppeared = expectation(description: "second tooltip attached")
        let firstClosed = expectation(description: "first tooltip closed once on valid replacement")
        let secondClosed = expectation(description: "second tooltip closed imperatively")
        let stalePrepared = expectation(description: "stale candidate preparation entered")
        let resume = BatchSignal(), events = BatchRecord<String>()
        let sdk = GravitySDK(apiKey: "anchor-replacement", section: "anchor-replacement", gravityEventCallback: { event in
            if let impression = event as? ContentImpressionEvent {
                events.append("impression:" + impression.content.contentId)
                if impression.content.contentId == "first" { firstAppeared.fulfill() }
                if impression.content.contentId == "second" { secondAppeared.fulfill() }
            }
            if let close = event as? ContentCloseEvent {
                events.append("close:" + close.content.contentId)
                if close.content.contentId == "first" { firstClosed.fulfill() }
                if close.content.contentId == "second" { secondClosed.fulfill() }
            }
        }, productViewBuilder: nil, productFilter: nil, uiSettings: nil,
            inAppPreparation: InAppPreparation { content, _ in
                if content.contentId == "failed" { return nil }
                if content.contentId == "stale" { stalePrepared.fulfill(); await resume.wait() }
                return content
            }, visibleImpressionStore: store)
        GravitySDK.initialize(sdk)
        sdk.setUser(userId: "replacement", sessionId: "replacement-session")
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let firstSelector = UUID().uuidString
        let (window, controller, _) = host(selector: firstSelector)
        defer { window.isHidden = true; window.rootViewController = nil }
        func answer(_ selector: String, _ contentId: String) {
            let content: [String: Any] = ["contentId": contentId, "contentType": "text", "deliveryMethod": "tooltip", "variables": ["frameUI": ["container": [:]], "elements": [["type": "text", "text": contentId]]]]
            server.reset(content: [["selector": selector, "payload": [["campaignId": contentId + "-campaign", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [content]]]]])
        }
        answer(firstSelector, "first")
        await sdk.fetchAnchorContent(selector: firstSelector, viewController: controller)
        await fulfillment(of: [firstAppeared], timeout: 3)
        let firstRoot = try XCTUnwrap(window.subviews.first { $0.accessibilityIdentifier == "gravity.tooltip" })
        answer(firstSelector, "failed")
        await sdk.fetchAnchorContent(selector: firstSelector, viewController: controller)
        XCTAssertTrue(window.subviews.first { $0.accessibilityIdentifier == "gravity.tooltip" } === firstRoot)
        XCTAssertFalse(events.values.contains("close:first"))
        answer(firstSelector, "stale")
        let stale = Task { await sdk.fetchAnchorContent(selector: firstSelector, viewController: controller) }
        await fulfillment(of: [stalePrepared], timeout: 3)
        stale.cancel()
        await resume.open()
        await stale.value
        XCTAssertTrue(window.subviews.first { $0.accessibilityIdentifier == "gravity.tooltip" } === firstRoot)
        XCTAssertFalse(events.values.contains("close:first"))
        answer(firstSelector, "second")
        await sdk.fetchAnchorContent(selector: firstSelector, viewController: controller)
        await fulfillment(of: [secondAppeared, firstClosed], timeout: 3)
        XCTAssertNil(firstRoot.superview)
        XCTAssertTrue(try XCTUnwrap(GravityAnchorRegistry.registration(selector: firstSelector)).hasOpenTooltip,
            "Removing the replaced tooltip must preserve the new tooltip's anchor ownership")
        XCTAssertEqual(window.subviews.filter { $0.accessibilityIdentifier == "gravity.tooltip" }.count, 1)
        XCTAssertEqual(events.values.filter { $0 == "close:first" }.count, 1)
        XCTAssertEqual(events.values.filter { $0.hasPrefix("impression:") }, ["impression:first", "impression:second"])
        await withCheckedContinuation { continuation in sdk.dismissInApp(contentId: "second") { removed in XCTAssertTrue(removed); continuation.resume() } }
        await fulfillment(of: [secondClosed], timeout: 3)
        XCTAssertEqual(events.values.filter { $0 == "close:first" }.count, 1)
    }

    @MainActor func testSharedAnchorPipelineLifecycleVectors() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "presentation-lifecycle", withExtension: "json"))
        let document = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: url))
        let vectors = document["vectors"]!.arrayValue!.filter { ["LIFE-057", "LIFE-058", "LIFE-059", "LIFE-060"].contains($0["id"]!.stringValue!) }
        XCTAssertEqual(vectors.count, 4)
        for vector in vectors {
            let id = vector["id"]!.stringValue!, outcome = vector["input"]!["anchorPipelineOutcome"]!.stringValue!
            let expected = vector["expectedOutcome"]!
            let loadsReceived = expectation(description: id + " load callbacks")
            loadsReceived.isInverted = true
            let impressionReceived = outcome == "success" ? expectation(description: id + " impression callback") : nil
            let events = BatchRecord<String>(), preparations = BatchRecord<String>(), sleeps = BatchRecord<UInt64>()
            var clock: TimeInterval = 0
            let selector = UUID().uuidString, campaign = UUID().uuidString
            let server = try RecordingServer()
            try await server.start()
            defer { server.stop() }
            let repo = GravityRepository(urlSession: .shared)
            let fixture = TemporarySDKFixture(apiKey: id, section: id)
            let store = VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json"))
            let sdk = GravitySDK(apiKey: id, section: id, gravityEventCallback: { event in
                if let load = event as? ContentLoadEvent { events.append("load:" + load.content.contentId); loadsReceived.fulfill() }
                if event is ContentImpressionEvent { events.append("impression"); impressionReceived?.fulfill() }
                if event is ContentCloseEvent { events.append("close") }
            }, productViewBuilder: nil, productFilter: nil, uiSettings: nil,
                inAppPreparation: InAppPreparation { content, _ in preparations.append(content.contentId); return content },
                visibleImpressionStore: store,
                presentationTiming: PresentationTiming(now: { clock }, sleep: { nanos in sleeps.append(nanos); clock += Double(nanos) / 1_000_000_000 }), repository: repo)
            GravitySDK.initialize(sdk)
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            sdk.setUser(userId: id, sessionId: id)
            let contents: [[String: Any]] = [
                ["contentId": "root", "contentType": "text", "deliveryMethod": "tooltip", "variables": [
                    "frameUI": ["container": ["style": ["backgroundColor": "#333333", "padding": ["left": 12, "right": 12, "top": 12, "bottom": 12]]]],
                    "elements": [["type": "text", "text": "Shared pipeline fixture", "style": ["textColor": "#ffffff"]]]]],
                ["contentId": "step2", "contentType": "text", "deliveryMethod": "modal", "step": 2, "variables": ["elements": [["type": "text", "text": "step"]]]]]
            server.reset(content: [["selector": selector, "payload": [["campaignId": campaign, "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": contents]]]])
            let controller = UIViewController()
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            let target = MeasuringAnchorView(selector: selector)
            target.frame = outcome == "measurement_failed" ? .zero : CGRect(x: 100, y: 250, width: 80, height: 44)
            if outcome != "missing_anchor" { controller.view.addSubview(target) }
            let rejected: InAppPresentationGate.Reservation?
            if outcome == "reservation_rejected" {
                rejected = try XCTUnwrap(sdk.presentationGate.reserve(campaignId: campaign, request: sdk.presentationGate.passiveRequest()))
            } else { rejected = nil }
            await sdk.fetchAnchorContent(selector: selector, viewController: controller)
            if let impressionReceived { await fulfillment(of: [impressionReceived], timeout: 3) }
            await fulfillment(of: [loadsReceived], timeout: 0.05)
            let loadedIds = events.values.filter { $0.hasPrefix("load:") }.map { String($0.dropFirst(5)) }
            let expectedLoadedIds = expected["loadedContentIds"]!.arrayValue!.compactMap(\.stringValue)
            // Host callbacks use independent Tasks, so compare a multiset while preserving exact counts.
            XCTAssertEqual(loadedIds.sorted(), expectedLoadedIds.sorted(), id)
            XCTAssertEqual(preparations.values.count, outcome == "measurement_failed" ? 0 : expected["preparationCalls"]!.intValue!, id)
            XCTAssertEqual(events.values.filter { $0 == "impression" }.count, expected["impressions"]!.intValue!, id)
            XCTAssertEqual(window.subviews.contains { $0.accessibilityIdentifier == "gravity.tooltip" }, expected["tooltipAttached"]!.boolValue!, id)
            XCTAssertFalse(events.values.contains("close"), id)
            // An unanswered target now consumes the pending budget without running preparation.
            XCTAssertEqual(sleeps.values, ["missing_anchor", "measurement_failed"].contains(outcome) ? [10_000_000_000] : [], id)
            if let rejected { sdk.presentationGate.cancel(rejected) }
            if expected["tooltipAttached"]!.boolValue! {
                await withCheckedContinuation { continuation in sdk.dismissInApp(contentId: "root") { _ in continuation.resume() } }
            } else {
                let released = try XCTUnwrap(sdk.presentationGate.reserve(campaignId: campaign, request: sdk.presentationGate.passiveRequest()), id)
                sdk.presentationGate.cancel(released)
            }
        }
    }

}

@MainActor private final class MeasuringAnchorView: GravityAnchorView {
    private(set) var measurementAttempts = 0
    override func convert(_ rect: CGRect, to view: UIView?) -> CGRect {
        if view is UIWindow { measurementAttempts += 1 }
        return super.convert(rect, to: view)
    }
}

private final class AnchorLifetimeHost: UIViewController {
    private let removed: () -> Void
    init(removed: @escaping () -> Void) { self.removed = removed; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { removed() }
}
