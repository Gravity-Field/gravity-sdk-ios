import Foundation
#if !CORE_TEST_HARNESS
import XCTest
@testable import GravitySDK
#endif

final class InAppPresentationGateTests: XCTestCase {
    func testConcurrentChooseReservesCampaignOnce() {
        let gate = InAppPresentationGate()
        let request = gate.beginRequest(location: "home", newScreen: true)
        let lock = NSLock()
        var winners = 0
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            if gate.reserve(campaignId: "campaign", request: request) != nil {
                lock.lock(); winners += 1; lock.unlock()
            }
        }
        XCTAssertEqual(winners, 1)
    }

    func testVisibleCloseKeepsReservationUntilAcknowledgementAndRejectsStaleResponse() throws {
        let gate = InAppPresentationGate()
        let first = gate.beginRequest(location: "home", newScreen: true)
        let reservation = try XCTUnwrap(gate.reserve(campaignId: "campaign", request: first))
        XCTAssertTrue(gate.present(reservation, contentIds: ["step1:event1", "step2:event1"]) { true })
        gate.visible(contentId: "step1:event1")
        gate.closed(contentId: "step1:event1")
        let inFlight = gate.beginRequest(location: "next", newScreen: true)
        XCTAssertNil(gate.reserve(campaignId: "campaign", request: inFlight))
        gate.acknowledged(contentId: "step2:event1")
        XCTAssertNil(gate.reserve(campaignId: "campaign", request: inFlight))
        let fresh = gate.beginRequest(location: "next", newScreen: false)
        XCTAssertNotNil(gate.reserve(campaignId: "campaign", request: fresh))
    }

    func testFailedPresentationAndCloseBeforeVisibilityReleaseCampaign() throws {
        let gate = InAppPresentationGate()
        let request = gate.beginRequest(location: "home", newScreen: true)
        let first = try XCTUnwrap(gate.reserve(campaignId: "c", request: request))
        XCTAssertFalse(gate.present(first, contentIds: ["c:e1"]) { false })
        let second = try XCTUnwrap(gate.reserve(campaignId: "c", request: request))
        XCTAssertTrue(gate.present(second, contentIds: ["c:e2"]) { true })
        gate.closed(contentId: "c:e2")
        XCTAssertNotNil(gate.reserve(campaignId: "c", request: request))
    }

    func testScreenChangeReleasesDelayedChooseAndOldCancellationCannotReleaseNewOwner() throws {
        let gate = InAppPresentationGate()
        let first = gate.beginRequest(location: "home", newScreen: true)
        let old = try XCTUnwrap(gate.reserve(campaignId: "c", request: first))
        let second = gate.beginRequest(location: "next", newScreen: true)
        XCTAssertFalse(gate.isCurrent(first))
        let current = try XCTUnwrap(gate.reserve(campaignId: "c", request: second))
        gate.cancel(old)
        var presented = false
        XCTAssertFalse(gate.present(old, contentIds: ["old"]) { presented = true; return true })
        XCTAssertFalse(presented)
        XCTAssertTrue(gate.present(current, contentIds: ["new"]) { true })
        XCTAssertNil(gate.reserve(campaignId: "c", request: second))
    }

    func testIdentityResetInvalidatesOldRequestAndLateAcknowledgement() throws {
        let gate = InAppPresentationGate()
        let oldRequest = gate.beginRequest(location: "home", newScreen: true)
        let old = try XCTUnwrap(gate.reserve(campaignId: "c", request: oldRequest))
        XCTAssertTrue(gate.present(old, contentIds: ["old:event"]) { true })
        gate.reset()
        let request = gate.beginRequest(location: "home", newScreen: true)
        let current = try XCTUnwrap(gate.reserve(campaignId: "c", request: request))
        XCTAssertTrue(gate.present(current, contentIds: ["new:event"]) { true })
        gate.acknowledged(contentId: "old:event")
        XCTAssertFalse(gate.isCurrent(oldRequest))
        XCTAssertNil(gate.reserve(campaignId: "c", request: request))
    }

    func testVisibleOfflineReservationDoesNotExpireOnNavigation() throws {
        var time: TimeInterval = 0
        let gate = InAppPresentationGate(now: { time })
        let request = gate.beginRequest(location: "home", newScreen: true)
        let reservation = try XCTUnwrap(gate.reserve(campaignId: "c", request: request))
        XCTAssertTrue(gate.present(reservation, contentIds: ["event"]) { true })
        gate.deliveryPending = { _ in true }
        gate.visible(contentId: "event", durable: true)
        gate.closed(contentId: "event")
        time = 3600
        let next = gate.beginRequest(location: "next", newScreen: true)
        XCTAssertNil(gate.reserve(campaignId: "c", request: next))
    }

    func testReloadedQueueAcknowledgementFencesStaleRequestsButAllowsFreshViews() throws {
        let gate = InAppPresentationGate()
        var pending = true
        gate.deliveryScope = { "A" }
        gate.deliveryPending = { _ in pending }
        let stale = gate.beginRequest(location: "home", newScreen: true)
        XCTAssertNil(gate.reserve(campaignId: "c", request: stale))
        gate.acknowledgeDelivery(scope: "B", campaignId: "c", contentId: "old")
        XCTAssertNil(gate.reserve(campaignId: "c", request: stale))
        gate.acknowledgeDelivery(scope: "A", campaignId: "c", contentId: "old")
        pending = false
        XCTAssertNil(gate.reserve(campaignId: "c", request: stale))
        let fresh = gate.beginRequest(location: "home", newScreen: false)
        XCTAssertNotNil(gate.reserve(campaignId: "c", request: fresh))
    }

    func testQueueArrivingAfterReservationCannotPresentAndOldUserAckCannotUnlock() throws {
        let gate = InAppPresentationGate()
        gate.deliveryScope = { "B" }
        let request = gate.beginRequest(location: "home", newScreen: true)
        let reservation = try XCTUnwrap(gate.reserve(campaignId: "c", request: request))
        gate.deliveryPending = { _ in true }
        var shown = false
        XCTAssertFalse(gate.present(reservation, contentIds: ["event"]) { shown = true; return true })
        XCTAssertFalse(shown)
        gate.deliveryPending = { _ in false }
        XCTAssertTrue(gate.present(reservation, contentIds: ["event"]) { true })
        gate.acknowledgeDelivery(scope: "A", campaignId: "c", contentId: "event")
        XCTAssertNil(gate.reserve(campaignId: "c", request: request))
    }

    func testAckFencesAlreadyReservedUnpresentedResponse() throws {
        let gate = InAppPresentationGate()
        gate.deliveryScope = { "A" }
        let request = gate.beginRequest(location: "home", newScreen: true)
        let reservation = try XCTUnwrap(gate.reserve(campaignId: "c", request: request))
        gate.acknowledgeDelivery(scope: "A", campaignId: "c", contentId: "old")
        XCTAssertFalse(gate.present(reservation, contentIds: ["new"]) { XCTFail("Stale choose cannot appear after ACK"); return true })
        gate.cancel(reservation)
        let fresh = gate.beginRequest(location: "home", newScreen: false)
        XCTAssertNotNil(gate.reserve(campaignId: "c", request: fresh))
    }

    func testLateDiscardCannotReleaseReplacementOpening() throws {
        let gate = InAppPresentationGate()
        gate.deliveryScope = { "A" }
        var queued = false
        gate.deliveryPending = { _ in queued }
        let first = gate.beginRequest(location: "home", newScreen: true)
        let old = try XCTUnwrap(gate.reserve(campaignId: "c", request: first))
        XCTAssertTrue(gate.present(old, contentIds: ["same"]) { true })
        queued = true
        gate.visible(contentId: "same", durable: true)
        queued = false // TTL expiry permits a replacement opening.
        let next = gate.beginRequest(location: "home", newScreen: false)
        let current = try XCTUnwrap(gate.reserve(campaignId: "c", request: next))
        XCTAssertTrue(gate.present(current, contentIds: ["same"]) { true })
        gate.discardDelivery(scope: "A", campaignId: "c", contentId: "same")
        XCTAssertNil(gate.reserve(campaignId: "c", request: next))
        queued = true
        gate.visible(contentId: "same", durable: true)
        gate.discardDelivery(scope: "A", campaignId: "c", contentId: "same")
        XCTAssertNil(gate.reserve(campaignId: "c", request: next))
    }

    func testMissingAcknowledgementExpiresAndCampaignsAreIndependent() throws {
        var time: TimeInterval = 0
        let gate = InAppPresentationGate(now: { time })
        let request = gate.beginRequest(location: "home", newScreen: true)
        let first = try XCTUnwrap(gate.reserve(campaignId: "c", request: request))
        XCTAssertTrue(gate.present(first, contentIds: ["c:event"]) { true })
        gate.visible(contentId: "c:event") // missing URL / disk failure still appeared
        gate.closed(contentId: "c:event")
        XCTAssertNotNil(gate.reserve(campaignId: "other", request: request))
        time = 59
        XCTAssertNil(gate.reserve(campaignId: "c", request: request))
        time = 60
        XCTAssertNotNil(gate.reserve(campaignId: "c", request: request))
    }
}

private actor AttemptCounter {
    var values: [String: Int] = [:]
    func next(_ url: String) -> Int { values[url, default: 0] += 1; return values[url]! }
    func count(_ url: String) -> Int { values[url, default: 0] }
}
private enum DeliveryFailure: Error { case transient, permanent }

final class VisibleImpressionDeliveryTests: XCTestCase {
    func testConcurrentCallbacksShareDeliveryAndSuccessIsNotResent() async {
        let counter = AttemptCounter()
        let delivery = VisibleImpressionDelivery(send: { url in
            _ = await counter.next(url)
            try await Task.sleep(nanoseconds: 10_000_000)
        })
        let results = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
            for _ in 0..<30 { group.addTask { await delivery.deliver(urls: ["event", "event"]) } }
            var results: [Bool] = []
            for await result in group { results.append(result) }
            return results
        }
        XCTAssertTrue(results.allSatisfy { $0 })
        let repeatResult = await delivery.deliver(urls: ["event"])
        XCTAssertTrue(repeatResult)
        let count = await counter.count("event")
        XCTAssertEqual(count, 1)
    }

    func testTransientErrorsRetryThreeTimesBeforeSuccess() async {
        let counter = AttemptCounter()
        let delivery = VisibleImpressionDelivery(send: { url in
            if await counter.next(url) < 3 { throw DeliveryFailure.transient }
        }, sleep: { _ in })
        let success = await delivery.deliver(urls: ["event"])
        let count = await counter.count("event")
        XCTAssertTrue(success)
        XCTAssertEqual(count, 3)
    }

    func testPartialFailureDoesNotResendSuccessfulUrlsAndDoesNotCacheFailure() async {
        let counter = AttemptCounter()
        let delivery = VisibleImpressionDelivery(send: { url in
            let count = await counter.next(url)
            if url == "bad" && count <= 3 { throw DeliveryFailure.transient }
        }, sleep: { _ in })
        let first = await delivery.deliver(urls: ["good", "bad"])
        let second = await delivery.deliver(urls: ["good", "bad"])
        let good = await counter.count("good")
        let bad = await counter.count("bad")
        XCTAssertFalse(first)
        XCTAssertTrue(second)
        XCTAssertEqual(good, 1)
        XCTAssertEqual(bad, 4)
    }

    func testPermanentErrorAndEmptyUrlsCannotAcknowledge() async {
        let counter = AttemptCounter()
        let delivery = VisibleImpressionDelivery(send: { url in
            _ = await counter.next(url); throw DeliveryFailure.permanent
        }, retryable: { _ in false }, sleep: { _ in XCTFail("Permanent failure must not retry") })
        let result = await delivery.deliver(urls: ["bad"])
        let empty = await delivery.deliver(urls: [])
        let count = await counter.count("bad")
        XCTAssertFalse(result)
        XCTAssertFalse(empty)
        XCTAssertEqual(count, 1)
    }

    func testCancelledTransportDoesNotCacheSuccess() async {
        let counter = AttemptCounter()
        let delivery = VisibleImpressionDelivery(send: { url in
            if await counter.next(url) == 1 { throw CancellationError() }
        }, sleep: { _ in })
        let first = await delivery.deliver(urls: ["event"])
        let second = await delivery.deliver(urls: ["event"])
        XCTAssertFalse(first)
        XCTAssertTrue(second)
    }
}

private final class EngagementURLProtocol: URLProtocol {
    static let lock = NSLock()
    static var statuses: [Int] = []
    static var requests: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let status = Self.statuses.removeFirst()
        Self.requests.append(request)
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class EngagementTransportTests: XCTestCase {
    private func transport(statuses: [Int]) -> EngagementTransport {
        EngagementURLProtocol.statuses = statuses
        EngagementURLProtocol.requests = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EngagementURLProtocol.self]
        return EngagementTransport(session: URLSession(configuration: config))
    }

    func testActualHttpTransportRetries500And429AndAccepts204() async {
        let transport = transport(statuses: [500, 429, 204])
        let delivery = VisibleImpressionDelivery(send: { try await transport.send(url: $0, headers: ["Authorization": "Bearer test-key"]) },
                                                retryable: EngagementTransport.isRetryable, sleep: { _ in })
        let success = await delivery.deliver(urls: ["https://tracking.test/engagement?event=WRIMP"])
        XCTAssertTrue(success)
        XCTAssertEqual(EngagementURLProtocol.requests.count, 3)
        XCTAssertEqual(EngagementURLProtocol.requests.first?.httpMethod, "GET")
        XCTAssertEqual(EngagementURLProtocol.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
    }

    func testActualHttp400CannotAcknowledgeOrRetry() async {
        let transport = transport(statuses: [400])
        let delivery = VisibleImpressionDelivery(send: { try await transport.send(url: $0) },
                                                retryable: EngagementTransport.isRetryable, sleep: { _ in XCTFail("400 must not retry") })
        let success = await delivery.deliver(urls: ["https://tracking.test/engagement"])
        XCTAssertFalse(success)
        XCTAssertEqual(EngagementURLProtocol.requests.count, 1)
    }

    func testDurableHttp400AndInvalidUrlDropWithoutAcknowledgement() async throws {
        for value in ["https://tracking.test/expired", "relative-path"] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("queue.json")
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            let store = VisibleImpressionStore(fileURL: url)
            try store.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: [value]))
            let transport = transport(statuses: [400])
            let delivery = VisibleImpressionDelivery(send: { try await transport.send(url: $0) },
                retryable: EngagementTransport.isRetryable,
                sleep: { _ in XCTFail("Permanent failure must not retry") }, store: store,
                acknowledged: { _ in XCTFail("Dropping is not a server acknowledgement") })
            await delivery.resumePending()
            XCTAssertFalse(store.contains(scope: "A", campaignId: "c"))
            XCTAssertTrue(VisibleImpressionStore(fileURL: url).entries.isEmpty)
            XCTAssertEqual(EngagementURLProtocol.requests.count, value == "relative-path" ? 0 : 1)
        }
    }

    func testMalformedUrlCannotAcknowledge() async {
        let transport = transport(statuses: [])
        let delivery = VisibleImpressionDelivery(send: { try await transport.send(url: $0) },
                                                retryable: EngagementTransport.isRetryable, sleep: { _ in XCTFail("Invalid URL must not retry") })
        let success = await delivery.deliver(urls: ["relative-path"])
        XCTAssertFalse(success)
        XCTAssertTrue(EngagementURLProtocol.requests.isEmpty)
    }
}

final class ModalVisibleImpressionTests: XCTestCase {
    func testFastExplicitCloseAndStepSignalsFireOnce() async throws {
        for milliseconds in [100, 200, 400] {
            var events = 0
            let opening = ModalImpressionSession(confirm: { events += 1; return true }, release: {})
            opening.confirmFrame(isActive: true)
            try await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000)
            let presentation = InAppPresentation(willClose: { opening.explicitClose() },
                performDismiss: { complete in
                    XCTAssertEqual(events, 1) // WRIMP precedes physical dismissal.
                    complete(true)
                }, didDismiss: { _ in })
            presentation.close()
            opening.confirmFrame(isActive: true) // next OPEN_STEP shares the opening
            opening.explicitClose()
            XCTAssertEqual(events, 1)
        }
    }

    func testFailedPersistenceStopsFurtherFrameAndCloseAttempts() {
        var attempts = 0
        var releases = 0
        let opening = ModalImpressionSession(confirm: { attempts += 1; return false }, release: { releases += 1 })
        opening.explicitClose()
        XCTAssertEqual(attempts, 0)
        for _ in 0..<100 {
            opening.confirmFrame(isActive: true)
            opening.explicitClose()
        }
        XCTAssertTrue(opening.hasFired)
        XCTAssertEqual(attempts, 1)
        opening.disappeared()
        XCTAssertEqual(releases, 1)
    }

    func testUnappearedAndInactiveDisposalReleasesWithoutImpression() {
        var events = 0
        var releases = 0
        let opening = ModalImpressionSession(confirm: { events += 1; return true }, release: { releases += 1 })
        opening.confirmFrame(isActive: false)
        opening.explicitClose()
        opening.disappeared()
        XCTAssertEqual(events, 0)
        XCTAssertEqual(releases, 1)
    }

    func testExplicitCloseAfterInactiveFrameKeepsConfirmedImpression() {
        var events = 0
        var releases = 0
        let opening = ModalImpressionSession(confirm: { events += 1; return true }, release: { releases += 1 })
        opening.confirmFrame(isActive: true)
        opening.confirmFrame(isActive: false) // sceneWillResignActive / sceneDidEnterBackground
        opening.explicitClose()
        opening.disappeared()
        XCTAssertEqual(events, 1)
        XCTAssertEqual(releases, 0)
    }

    func testConcurrentDetectorAndCloseUseOneAtomicFlag() {
        var events = 0
        let opening = ModalImpressionSession(confirm: { events += 1; return true }, release: {})
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            opening.confirmFrame(isActive: true)
            opening.explicitClose()
        }
        XCTAssertTrue(opening.hasFired)
        XCTAssertEqual(events, 1)
    }
}

private actor HeldImpressionSend {
    private var started = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var completion: CheckedContinuation<Void, Never>?

    func send() async {
        started = true
        startedWaiters.forEach { $0.resume() }
        startedWaiters.removeAll()
        await withCheckedContinuation { completion = $0 }
    }
    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }
    func finish() { completion?.resume(); completion = nil }
}

private actor ManualRetryClock {
    private var delays: [UInt64] = []
    private var waiter: CheckedContinuation<UInt64, Never>?
    private var sleepers: [CheckedContinuation<Void, Never>] = []

    func sleep(_ delay: UInt64) async {
        await withCheckedContinuation { continuation in
            sleepers.append(continuation)
            if let waiter { self.waiter = nil; waiter.resume(returning: delay) }
            else { delays.append(delay) }
        }
    }

    func nextDelay() async -> UInt64 {
        if !delays.isEmpty { return delays.removeFirst() }
        return await withCheckedContinuation { waiter = $0 }
    }

    func advance() {
        let pending = sleepers
        sleepers.removeAll()
        pending.forEach { $0.resume() }
    }
}

final class DurableVisibleImpressionTests: XCTestCase {
    private func temporaryStore() -> (URL, VisibleImpressionStore) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("wrimp.json")
        return (url, VisibleImpressionStore(fileURL: url))
    }

    func testProtectionAndDeliveryEndExactlyAtTheirAgeLimits() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("queue.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let created = Date(timeIntervalSince1970: 1_795_262_400)
        var time = created
        let store = VisibleImpressionStore(fileURL: url, now: { time })
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: ["pending"], createdAt: created))
        time = created.addingTimeInterval(86_400 - 0.001)
        XCTAssertTrue(store.protects(scope: "A", campaignId: "c"))
        time = created.addingTimeInterval(86_400)
        XCTAssertFalse(store.protects(scope: "A", campaignId: "c"))
        XCTAssertEqual(store.entries.count, 1)
        time = created.addingTimeInterval(604_800 - 0.001)
        XCTAssertEqual(store.entries.count, 1)
        time = created.addingTimeInterval(604_800)
        XCTAssertTrue(store.entries.isEmpty)
        try store.prune()
        let reloaded = VisibleImpressionStore(fileURL: url, now: { time })
        XCTAssertTrue(reloaded.entries.isEmpty)
    }

    func testNamespaceFilesExpireExactlyAtDeliveryTtl() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let time = Date(timeIntervalSince1970: 1_795_262_400)
        for suffix in ["json", "json.tmp", "json.corrupt"] {
            let expired = root.appendingPathComponent(String(repeating: "a", count: 64) + "." + suffix)
            let live = root.appendingPathComponent(String(repeating: "b", count: 64) + "." + suffix)
            for (url, age) in [(expired, 604_800.0), (live, 604_800 - 0.001)] {
                try Data("[]".utf8).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: time.addingTimeInterval(-age)], ofItemAtPath: url.path)
            }
        }
        _ = VisibleImpressionStore(fileURL: root.appendingPathComponent(String(repeating: "c", count: 64) + ".json"), now: { time }, scheduleMaintenance: { $0() })
        for suffix in ["json", "json.tmp", "json.corrupt"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(String(repeating: "a", count: 64) + "." + suffix).path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(String(repeating: "b", count: 64) + "." + suffix).path))
        }
    }

    func testInitialRestoreWaitHasDeadlineAndCanBeCancelledWithoutInventingProtection() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("queue.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let io = DispatchQueue(label: "test.restore-deadline")
        io.suspend()
        let store = VisibleImpressionStore(fileURL: file, loadsAsynchronously: true, ioQueue: io)
        let timedOut = await store.waitUntilLoaded(timeout: 0.01)
        XCTAssertFalse(timedOut)
        XCTAssertFalse(store.protects(scope: "A", campaignId: "unrelated"))
        let waiter = Task { await store.waitUntilLoaded() }
        await Task.yield()
        waiter.cancel()
        let cancelled = await waiter.value
        XCTAssertFalse(cancelled)
        io.resume()
        let restored = await store.waitUntilLoaded()
        XCTAssertTrue(restored)
        XCTAssertFalse(store.protects(scope: "A", campaignId: "unrelated"))
    }

    func testAsyncRestoreAndEnqueueProtectBeforeDiskAndSendOnlyAfterPersistence() async throws {
        let (url, seed) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try seed.insert(.init(id: UUID(), scope: "A", campaignId: "restored", contentId: "old", urls: ["old-url"]))
        let io = DispatchQueue(label: "test.WRIMP.io")
        io.suspend()
        let store = VisibleImpressionStore(fileURL: url, loadsAsynchronously: true, ioQueue: io)
        let gate = InAppPresentationGate()
        gate.deliveryPending = { store.protects(scope: "A", campaignId: $0) }
        let request = gate.beginRequest(location: "home", newScreen: true)
        // An unloaded snapshot must not manufacture protection for any campaign.
        // The production presentation path awaits restoration before asking the gate.
        XCTAssertFalse(store.protects(scope: "A", campaignId: "restored"))
        XCTAssertFalse(store.protects(scope: "A", campaignId: "other"))
        io.resume()
        let loaded = await store.waitUntilLoaded()
        XCTAssertTrue(loaded)
        XCTAssertNil(gate.reserve(campaignId: "restored", request: request))
        XCTAssertNotNil(gate.reserve(campaignId: "other", request: request))

        io.suspend()
        let entry = VisibleImpressionStore.Entry(id: UUID(), scope: "A", campaignId: "new", contentId: "new-event", urls: ["new-url"])
        store.enqueue(entry) { result in
            if case .failure = result { XCTFail("Background persistence should succeed") }
            XCTAssertFalse(Thread.isMainThread)
            let disk = VisibleImpressionStore(fileURL: url)
            XCTAssertTrue(disk.contains(scope: "A", campaignId: "new"))
        }
        XCTAssertTrue(store.protects(scope: "A", campaignId: "new"))
        XCTAssertFalse(store.contains(scope: "A", campaignId: "new")) // not eligible for delivery yet
        XCTAssertNil(gate.reserve(campaignId: "new", request: request))
        let counter = AttemptCounter()
        let delivery = VisibleImpressionDelivery(send: { value in
            let disk = VisibleImpressionStore(fileURL: url)
            XCTAssertTrue(disk.entries.contains { $0.urls.contains(value) })
            _ = await counter.next(value)
        }, store: store)
        let drain = Task { await delivery.resumePending() }
        let beforeWrite = await counter.count("new-url")
        XCTAssertEqual(beforeWrite, 0)
        io.resume()
        await drain.value
        let sent = await counter.count("new-url")
        XCTAssertEqual(sent, 1)
        XCTAssertFalse(store.protects(scope: "A", campaignId: "new"))
        await delivery.stop()
    }

    func testExponentialRetryCapsAndResetsOnNetworkRestoreAndInsert() async throws {
        let (url, store) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "e", urls: ["original"]))
        let clock = ManualRetryClock()
        let delivery = VisibleImpressionDelivery(send: { _ in throw DeliveryFailure.transient },
            sleep: { _ in }, store: store, retrySleep: { await clock.sleep($0) })
        await delivery.resumePending()
        for seconds: UInt64 in [30, 60, 120, 240, 480, 900, 900] {
            let delay = await clock.nextDelay()
            XCTAssertEqual(delay, seconds * 1_000_000_000)
            await clock.advance()
        }
        let capped = await clock.nextDelay()
        XCTAssertEqual(capped, 900_000_000_000)
        await delivery.networkChanged(available: false)
        await delivery.networkChanged(available: true)
        let restored = await clock.nextDelay()
        XCTAssertEqual(restored, 30_000_000_000)
        await clock.advance() // includes the cancelled pre-restore timer
        let afterRestore = await clock.nextDelay()
        XCTAssertEqual(afterRestore, 60_000_000_000)
        store.observeInsert { Task { await delivery.resumePending() } }
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "new", contentId: "e2", urls: ["new"]))
        let inserted = await clock.nextDelay()
        XCTAssertEqual(inserted, 30_000_000_000)
        await delivery.stop()
        await clock.advance()
    }

    func testLegacyUserSnapshotIsRemovedOnLoadAndRewrite() throws {
        let (url, store) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let entry = VisibleImpressionStore.Entry(id: UUID(), scope: "section/user-A", campaignId: "campaign",
            contentId: "event", urls: ["original-url"])
        try store.insert(entry)
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
        record["user"] = "{\"attributes\":{\"email\":\"private@example.test\"}}"
        try JSONSerialization.data(withJSONObject: [record]).write(to: url)
        let legacyQuarantine = url.appendingPathExtension("corrupt")
        try Data("legacy private@example.test".utf8).write(to: legacyQuarantine)
        let reloaded = VisibleImpressionStore(fileURL: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyQuarantine.path))
        XCTAssertEqual(reloaded.entries.first?.scope, "section/user-A")
        XCTAssertEqual(reloaded.entries.first?.urls, ["original-url"])
        XCTAssertEqual(reloaded.entries.first?.createdAt, entry.createdAt)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        XCTAssertNil(saved.first?["user"])
        let savedText = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        XCTAssertFalse(savedText.contains("private@example.test"))
        // Partial corruption must not create another file containing recovered or raw data.
        try JSONSerialization.data(withJSONObject: [record, ["broken": true]]).write(to: url)
        let recovered = VisibleImpressionStore(fileURL: url)
        XCTAssertEqual(recovered.entries.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyQuarantine.path))
        let recoveredText = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        XCTAssertFalse(recoveredText.contains("private@example.test"))

    }

    func testOfflineCloseReloadRestoreAndUserSectionIsolation() async throws {
        let (url, store) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let event = VisibleImpressionStore.Entry(id: UUID(), scope: "section-A/user-A", campaignId: "campaign",
                                                 contentId: "original", urls: ["https://tracking.test/original?user=A"])
        try store.insert(event)
        let gate = InAppPresentationGate()
        gate.deliveryPending = { store.protects(scope: "section-A/user-A", campaignId: $0) }
        let request = gate.beginRequest(location: "next", newScreen: true)
        XCTAssertNil(gate.reserve(campaignId: "campaign", request: request))
        let counter = AttemptCounter()
        let delivery = VisibleImpressionDelivery(send: { value in
            XCTAssertEqual(value, "https://tracking.test/original?user=A")
            _ = await counter.next(value)
            throw DeliveryFailure.transient
        }, sleep: { _ in }, store: store)
        await delivery.resumePending()
        XCTAssertTrue(store.contains(scope: "section-A/user-A", campaignId: "campaign"))
        let reloaded = VisibleImpressionStore(fileURL: url)
        XCTAssertEqual(reloaded.entries.first?.scope, "section-A/user-A")
        XCTAssertFalse(reloaded.contains(scope: "section-A/user-B", campaignId: "campaign"))
        XCTAssertFalse(reloaded.contains(scope: "section-B/user-A", campaignId: "campaign"))
        let restored = VisibleImpressionDelivery(send: { value in
            XCTAssertEqual(value, "https://tracking.test/original?user=A")
        }, store: reloaded)
        await restored.resumePending()
        XCTAssertTrue(reloaded.entries.isEmpty)
        let afterRestart = VisibleImpressionStore(fileURL: url)
        XCTAssertTrue(afterRestart.entries.isEmpty)
    }

    func testQueuedEventWaitsForSdkStartAndThenDeliversOnce() async throws {
        let (url, store) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: ["pending"]))
        let counter = AttemptCounter()
        let delivery = VisibleImpressionDelivery(send: { _ = await counter.next($0) }, store: store, startsSuspended: true)
        await delivery.resumePending()
        let beforeStart = await counter.count("pending")
        XCTAssertEqual(beforeStart, 0)
        XCTAssertTrue(store.contains(scope: "A", campaignId: "c"))
        await delivery.start()
        let afterStart = await counter.count("pending")
        XCTAssertEqual(afterStart, 1)
        XCTAssertTrue(store.entries.isEmpty)
        await delivery.stop()
    }

    func testFreshOpeningCanReuseUrlAfterAcknowledgement() async throws {
        let (url, store) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let counter = AttemptCounter()
        let delivery = VisibleImpressionDelivery(send: { _ = await counter.next($0) }, store: store)
        for _ in 0..<2 {
            try store.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: ["same"]))
            await delivery.resumePending()
            XCTAssertTrue(store.entries.isEmpty)
        }
        let count = await counter.count("same")
        XCTAssertEqual(count, 2)
    }

    func testPermanentRejectionDropsEventAndReleasesProtection() async throws {
        let (url, store) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: ["bad"]))
        let gate = InAppPresentationGate()
        gate.deliveryScope = { "A" }
        let request = gate.beginRequest(location: "home", newScreen: true)
        let reservation = try XCTUnwrap(gate.reserve(campaignId: "c", request: request))
        XCTAssertTrue(gate.present(reservation, contentIds: ["event"]) { true })
        gate.deliveryPending = { store.protects(scope: "A", campaignId: $0) }
        gate.visible(contentId: "event", durable: true)
        let counter = AttemptCounter()
        let delivery = VisibleImpressionDelivery(send: { value in
            _ = await counter.next(value)
            throw DeliveryFailure.permanent
        }, retryable: { _ in false }, store: store, discarded: { entry in
            gate.discardDelivery(scope: entry.scope, campaignId: entry.campaignId, contentId: entry.contentId)
        })
        await delivery.resumePending()
        await delivery.resumePending()
        let count = await counter.count("bad")
        XCTAssertEqual(count, 1)
        let reload = VisibleImpressionStore(fileURL: url)
        XCTAssertTrue(reload.entries.isEmpty)
        XCTAssertFalse(reload.contains(scope: "A", campaignId: "c"))
        XCTAssertNotNil(gate.reserve(campaignId: "c", request: request))
    }

    func testProtectionEndsAt24HoursAcrossRestartButDeliveryContinuesUntilSevenDays() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("queue.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let shownAt = Date(timeIntervalSince1970: 1000)
        var time = shownAt
        let store = VisibleImpressionStore(fileURL: url, now: { time })
        let gate = InAppPresentationGate()
        let request = gate.beginRequest(location: "home", newScreen: true)
        let reservation = try XCTUnwrap(gate.reserve(campaignId: "c", request: request))
        XCTAssertTrue(gate.present(reservation, contentIds: ["event"]) { true })
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: ["original-A"], createdAt: shownAt))
        gate.deliveryPending = { store.protects(scope: "A", campaignId: $0) }
        gate.visible(contentId: "event", durable: true)
        time = shownAt.addingTimeInterval(86_399)
        let beforeBoundaryRestart = VisibleImpressionStore(fileURL: url, now: { time })
        XCTAssertTrue(beforeBoundaryRestart.protects(scope: "A", campaignId: "c"))
        XCTAssertEqual(beforeBoundaryRestart.entries.first?.createdAt, shownAt)
        XCTAssertNil(gate.reserve(campaignId: "c", request: request))
        time = shownAt.addingTimeInterval(86_400)
        XCTAssertNotNil(gate.reserve(campaignId: "c", request: request)) // release without ACK-fence
        XCTAssertTrue(store.contains(scope: "A", campaignId: "c"))
        let reloaded = VisibleImpressionStore(fileURL: url, now: { time })
        let restarted = InAppPresentationGate()
        restarted.deliveryPending = { reloaded.protects(scope: "A", campaignId: $0) }
        let next = restarted.beginRequest(location: "home", newScreen: true)
        XCTAssertNotNil(restarted.reserve(campaignId: "c", request: next))
        let counter = AttemptCounter()
        let offline = VisibleImpressionDelivery(send: { value in
            XCTAssertEqual(value, "original-A")
            _ = await counter.next(value)
            throw DeliveryFailure.transient
        }, sleep: { _ in }, store: reloaded)
        await offline.resumePending()
        XCTAssertTrue(reloaded.contains(scope: "A", campaignId: "c"))
        let attempts = await counter.count("original-A")
        XCTAssertEqual(attempts, 3)
        time = shownAt.addingTimeInterval(604_799)
        let restored = VisibleImpressionDelivery(send: { value in
            XCTAssertEqual(value, "original-A")
            _ = await counter.next(value)
        }, store: reloaded)
        await restored.resumePending()
        XCTAssertTrue(reloaded.entries.isEmpty)
        let count = await counter.count("original-A")
        XCTAssertEqual(count, 4)
        await offline.stop()
    }

    func testInFlightSendCannotExtendProtectionPast24Hours() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("queue.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let shownAt = Date(timeIntervalSince1970: 1000)
        var time = shownAt.addingTimeInterval(86_399)
        let store = VisibleImpressionStore(fileURL: url, now: { time })
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: ["held"], createdAt: shownAt))
        let gate = InAppPresentationGate()
        gate.deliveryPending = { store.protects(scope: "A", campaignId: $0) }
        let request = gate.beginRequest(location: "home", newScreen: true)
        XCTAssertNil(gate.reserve(campaignId: "c", request: request))
        let transport = HeldImpressionSend()
        let delivery = VisibleImpressionDelivery(send: { _ in await transport.send() }, store: store)
        let drain = Task { await delivery.resumePending() }
        await transport.waitUntilStarted()
        time = shownAt.addingTimeInterval(86_400)
        XCTAssertNotNil(gate.reserve(campaignId: "c", request: request))
        XCTAssertTrue(store.contains(scope: "A", campaignId: "c"))
        await transport.finish()
        await drain.value
        XCTAssertTrue(store.entries.isEmpty)
    }

    func testByteCapacityEvictsOldestAndKeepsNewestWrimp() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("queue.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var time = Date(timeIntervalSince1970: 1000)
        let store = VisibleImpressionStore(fileURL: url, now: { time })
        for index in 1...4 {
            time = time.addingTimeInterval(1)
            try store.insert(.init(id: UUID(), scope: "A", campaignId: "c-\(index)", contentId: "event", urls: ["url-\(index)" + String(repeating: "x", count: 270_000)], createdAt: time))
        }
        XCTAssertEqual(store.entries.map { $0.campaignId }, ["c-2", "c-3", "c-4"])
        XCTAssertFalse(store.protects(scope: "A", campaignId: "c-1"))
        XCTAssertTrue(store.protects(scope: "A", campaignId: "c-4"))
        let bytes = try Data(contentsOf: url)
        XCTAssertTrue(bytes.count <= 1_048_576)
        let reload = VisibleImpressionStore(fileURL: url, now: { time })
        XCTAssertEqual(reload.entries.map { $0.urls }, [2, 3, 4].map { ["url-\($0)" + String(repeating: "x", count: 270_000)] })
        // Insertion priority does not depend on the caller's timestamp (e.g. clock correction).
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "incoming", contentId: "event", urls: ["new-url" + String(repeating: "x", count: 270_000)], createdAt: Date(timeIntervalSince1970: 1000)))
        XCTAssertEqual(store.entries.map { $0.campaignId }, ["incoming", "c-3", "c-4"])
    }

    func testNamespaceSweepIsBoundedAndPreservesFreshCurrentAndUnrelatedFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let time = Date(timeIntervalSince1970: 1_795_219_200) // a set clock (2026-11-21)
        let stale = time.addingTimeInterval(-604_801)
        var expired: [URL] = []
        for index in 0..<40 {
            let file = root.appendingPathComponent(String(format: "%064x", index) + (index % 2 == 0 ? ".json" : ".json.corrupt"))
            try Data("private-user-snapshot".utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: stale], ofItemAtPath: file.path)
            expired.append(file)
        }
        let fresh = root.appendingPathComponent(String(repeating: "e", count: 64) + ".json")
        let unrelated = root.appendingPathComponent("host.txt")
        let current = root.appendingPathComponent(String(repeating: "f", count: 64) + ".json")
        try Data("[]".utf8).write(to: fresh)
        try Data("unrelated".utf8).write(to: unrelated)
        try Data("[]".utf8).write(to: current)
        try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: fresh.path)
        try FileManager.default.setAttributes([.modificationDate: stale], ofItemAtPath: unrelated.path)
        try FileManager.default.setAttributes([.modificationDate: stale], ofItemAtPath: current.path)
        _ = VisibleImpressionStore(fileURL: current, now: { time }, scheduleMaintenance: { $0() })
        XCTAssertEqual(expired.filter { FileManager.default.fileExists(atPath: $0.path) }.count, 8)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: current.path))
        _ = VisibleImpressionStore(fileURL: current, now: { time }, scheduleMaintenance: { $0() })
        XCTAssertFalse(expired.contains { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testSweepRemovesOnlyNamespaceNames() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let time = Date(timeIntervalSince1970: 1_795_219_200)
        let own = String(repeating: "a", count: 64) + ".json"
        let other = String(repeating: "b", count: 64) + ".json"
        let kept = ["other.json", "notes.txt", "README.corrupt",
                    String(repeating: "D", count: 64) + ".json",
                    String(repeating: "a", count: 63) + ".json",
                    String(repeating: "a", count: 65) + ".json",
                    "prefix" + other, other + ".bak", other + "\n", other + ".tmp\n", own]
        let removed = [other, other + ".tmp", other + ".corrupt", own + ".tmp", own + ".corrupt"]
        for name in kept + removed {
            let url = root.appendingPathComponent(name)
            try Data("[]".utf8).write(to: url)
            try manager.setAttributes([.modificationDate: time.addingTimeInterval(-604_801)], ofItemAtPath: url.path)
        }
        let symlink = root.appendingPathComponent(String(repeating: "c", count: 64) + ".json")
        try manager.createSymbolicLink(at: symlink, withDestinationURL: root.appendingPathComponent("notes.txt"))
        let live = root.appendingPathComponent(own)
        _ = VisibleImpressionStore(fileURL: live, now: { time }, scheduleMaintenance: { $0() })
        for name in kept { XCTAssertTrue(manager.fileExists(atPath: root.appendingPathComponent(name).path)) }
        for name in removed { XCTAssertFalse(manager.fileExists(atPath: root.appendingPathComponent(name).path)) }
        let isSymlink = try symlink.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink
        XCTAssertEqual(isSymlink, true)

        // Own temporary files stay until the TTL; loading immediately removes a legacy quarantine.
        for suffix in ["tmp", "corrupt"] {
            let url = live.appendingPathExtension(suffix)
            try Data("[]".utf8).write(to: url)
            try manager.setAttributes([.modificationDate: time.addingTimeInterval(-604_800 + 0.001)], ofItemAtPath: url.path)
        }
        _ = VisibleImpressionStore(fileURL: live, now: { time }, scheduleMaintenance: { $0() })
        XCTAssertTrue(manager.fileExists(atPath: live.appendingPathExtension("tmp").path))
        XCTAssertFalse(manager.fileExists(atPath: live.appendingPathExtension("corrupt").path))
        _ = VisibleImpressionStore(fileURL: live, now: { time.addingTimeInterval(0.001) }, scheduleMaintenance: { $0() })
        XCTAssertFalse(manager.fileExists(atPath: live.appendingPathExtension("tmp").path))
        XCTAssertFalse(manager.fileExists(atPath: live.appendingPathExtension("corrupt").path))
        XCTAssertTrue(manager.fileExists(atPath: live.path))
    }

    func testExpiredQueueReleasesVisibleReservationWithoutAckFence() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("queue.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var time = Date(timeIntervalSince1970: 1000)
        let store = VisibleImpressionStore(fileURL: url, now: { time })
        let gate = InAppPresentationGate()
        let request = gate.beginRequest(location: "home", newScreen: true)
        let reservation = try XCTUnwrap(gate.reserve(campaignId: "c", request: request))
        XCTAssertTrue(gate.present(reservation, contentIds: ["event"]) { true })
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: ["expired"], createdAt: time))
        gate.deliveryPending = { store.protects(scope: "A", campaignId: $0) }
        gate.visible(contentId: "event", durable: true)
        XCTAssertNil(gate.reserve(campaignId: "c", request: request))
        time = time.addingTimeInterval(VisibleImpressionStore.deliveryTimeToLive)
        XCTAssertFalse(store.contains(scope: "A", campaignId: "c"))
        XCTAssertNotNil(gate.reserve(campaignId: "c", request: request))
        let delivery = VisibleImpressionDelivery(send: { _ in XCTFail("Expired events must never send") }, store: store)
        await delivery.resumePending()
        XCTAssertTrue(VisibleImpressionStore(fileURL: url, now: { time }).entries.isEmpty)
    }

    func testCorruptStoreRecoversWithoutCreatingQuarantine() throws {
        let (url, _) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let junk = Data("not JSON".utf8)
        try junk.write(to: url)
        var diagnostics: [String] = []
        let store = VisibleImpressionStore(fileURL: url, log: { diagnostics.append($0) })
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertEqual(diagnostics.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("corrupt").path))
        let saved = try Data(contentsOf: url)
        XCTAssertEqual(saved, Data("[]".utf8))
        let entry = VisibleImpressionStore.Entry(id: UUID(), scope: "A", campaignId: "good", contentId: "event", urls: ["url"])
        var valid = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(entry)) as? [String: Any])
        valid.removeValue(forKey: "createdAt") // v1 migration
        valid["futureField"] = "ignored"
        let mixed = try JSONSerialization.data(withJSONObject: [valid, ["scope": "missing-required-fields"]])
        try mixed.write(to: url)
        let recovered = VisibleImpressionStore(fileURL: url, log: { diagnostics.append($0) })
        XCTAssertEqual(recovered.entries.map { $0.campaignId }, ["good"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("corrupt").path))
        XCTAssertEqual(VisibleImpressionStore(fileURL: url).entries.count, 1)
    }

    func testUnreadableFileIsPreservedAndRetriedBeforeInsert() throws {
        let (url, _) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var diagnostics: [String] = []
        let store = VisibleImpressionStore(fileURL: url, log: { diagnostics.append($0) })
        let entry = VisibleImpressionStore.Entry(id: UUID(), scope: "A", campaignId: "new", contentId: "event", urls: ["url"])
        do { try store.insert(entry); XCTFail("Unreadable queue must never be overwritten") } catch {}
        XCTAssertEqual(diagnostics.count, 1)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        try FileManager.default.removeItem(at: url)
        let old = VisibleImpressionStore.Entry(id: UUID(), scope: "A", campaignId: "old", contentId: "event", urls: ["url"])
        try JSONEncoder().encode([old]).write(to: url)
        try store.insert(entry)
        XCTAssertEqual(Set(store.entries.map { $0.campaignId }), Set(["old", "new"]))
    }

    func testQueueCapacityAndBackupExclusion() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("queue.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var time = Date(timeIntervalSince1970: 1000)
        let store = VisibleImpressionStore(fileURL: url, now: { time })
        for index in 0...VisibleImpressionStore.maximumEntries {
            time = time.addingTimeInterval(1)
            try store.insert(.init(id: UUID(), scope: "A", campaignId: "c-\(index)", contentId: "event", urls: ["url"], createdAt: time))
        }
        XCTAssertEqual(store.entries.count, 256)
        XCTAssertFalse(store.contains(scope: "A", campaignId: "c-0"))
        XCTAssertTrue(store.contains(scope: "A", campaignId: "c-256"))
        do {
            try store.insert(.init(id: UUID(), scope: "A", campaignId: "oversized", contentId: "event", urls: [String(repeating: "x", count: 1_048_577)]))
            XCTFail("Oversized write must fail before replacing the queue")
        } catch {}
        XCTAssertEqual(store.entries.count, 256)
        let fileBackup = try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        let directoryBackup = try url.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(fileBackup, true)
        XCTAssertEqual(directoryBackup, true)
    }

    func testPersistencePrecedesSendAndSuccessfulUrlsAreRemoved() async throws {
        let (url, store) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let event = VisibleImpressionStore.Entry(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: ["first", "second"])
        try store.insert(event)
        let delivery = VisibleImpressionDelivery(send: { value in
            let disk = VisibleImpressionStore(fileURL: url)
            XCTAssertTrue(disk.entries.contains { $0.urls.contains(value) })
            if value == "second" { throw DeliveryFailure.permanent }
        }, retryable: { _ in false }, store: store)
        await delivery.resumePending()
        XCTAssertTrue(store.entries.isEmpty)
    }
}

/// A device without a clock battery shows a WRIMP at 1970 and syncs later (N9, Flutter `ageAt`).
final class VisibleImpressionClockTests: XCTestCase {
    private let unset = Date(timeIntervalSince1970: 1000)
    private let synced = Date(timeIntervalSince1970: 1_795_219_200) // 2026-11-21T00:00Z

    private func temporaryURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("wrimp.json")
    }

    private func storedCreatedAt(_ url: URL) throws -> [Date?] {
        try JSONDecoder().decode([VisibleImpressionStore.Entry].self, from: Data(contentsOf: url)).map { $0.createdAt }
    }

    func testAgeIsZeroForTimeTakenBeforeClockWasSet() {
        let floor = WallClock.minPlausible
        XCTAssertEqual(VisibleImpressionStore.age(of: unset, at: synced), 0)
        XCTAssertEqual(VisibleImpressionStore.age(of: floor.addingTimeInterval(-1), at: floor), 0)
        XCTAssertEqual(VisibleImpressionStore.age(of: floor, at: floor.addingTimeInterval(5)), 5)
        XCTAssertEqual(VisibleImpressionStore.age(of: synced, at: synced.addingTimeInterval(86_400)), 86_400)
        XCTAssertEqual(VisibleImpressionStore.age(of: unset, at: unset.addingTimeInterval(7)), 7)
        XCTAssertEqual(VisibleImpressionStore.age(of: synced, at: unset), unset.timeIntervalSince(synced))
    }

    func testWrimpShownBeforeClockSyncKeepsProtectionAndIsRestampedOnLoad() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var time = unset
        let store = VisibleImpressionStore(fileURL: url, now: { time })
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: ["url"], createdAt: unset))
        time = synced
        XCTAssertTrue(store.protects(scope: "A", campaignId: "c"))
        XCTAssertTrue(store.contains(scope: "A", campaignId: "c"))
        XCTAssertEqual(store.entries.count, 1)
        let reloaded = VisibleImpressionStore(fileURL: url, now: { time })
        XCTAssertEqual(reloaded.entries.first?.createdAt, synced)
        let stored1 = try storedCreatedAt(url)
        XCTAssertEqual(stored1, [synced])
        time = synced.addingTimeInterval(86_399)
        XCTAssertTrue(reloaded.protects(scope: "A", campaignId: "c"))
        time = synced.addingTimeInterval(86_400)
        XCTAssertFalse(reloaded.protects(scope: "A", campaignId: "c"))
        XCTAssertTrue(reloaded.contains(scope: "A", campaignId: "c"))
        time = synced.addingTimeInterval(604_799)
        XCTAssertEqual(reloaded.entries.count, 1)
        time = synced.addingTimeInterval(604_800)
        XCTAssertTrue(reloaded.entries.isEmpty)
    }

    func testClockSetDuringRuntimeRestampsOnceOnPruneAndPersists() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var time = unset
        let store = VisibleImpressionStore(fileURL: url, now: { time })
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: ["url"], createdAt: unset))
        try store.prune()
        let stored2 = try storedCreatedAt(url)
        XCTAssertEqual(stored2, [unset]) // nothing to stamp while the clock is not set
        time = synced
        try store.prune()
        XCTAssertEqual(store.entries.first?.createdAt, synced)
        let stored3 = try storedCreatedAt(url)
        XCTAssertEqual(stored3, [synced])
        time = synced.addingTimeInterval(100)
        try store.prune()
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "other", contentId: "event", urls: ["other"]))
        XCTAssertEqual(store.entries.first { $0.campaignId == "c" }?.createdAt, synced) // no drift
        time = synced.addingTimeInterval(86_399)
        XCTAssertTrue(store.protects(scope: "A", campaignId: "c"))
        time = synced.addingTimeInterval(86_400)
        XCTAssertFalse(store.protects(scope: "A", campaignId: "c"))
        time = synced.addingTimeInterval(604_800)
        XCTAssertFalse(store.contains(scope: "A", campaignId: "c"))
    }

    func testImplausibleClockDoesNotClampRealCreationTimes() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var time = synced
        let store = VisibleImpressionStore(fileURL: url, now: { time })
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: ["url"], createdAt: synced))
        time = unset
        let reloaded = VisibleImpressionStore(fileURL: url, now: { time })
        XCTAssertEqual(reloaded.entries.first?.createdAt, synced)
        let stored4 = try storedCreatedAt(url)
        XCTAssertEqual(stored4, [synced])
        XCTAssertTrue(reloaded.protects(scope: "A", campaignId: "c"))
        try reloaded.insert(.init(id: UUID(), scope: "A", campaignId: "late", contentId: "event", urls: ["late"], createdAt: synced))
        XCTAssertEqual(reloaded.entries.first { $0.campaignId == "late" }?.createdAt, synced)
        time = synced.addingTimeInterval(86_400)
        XCTAssertFalse(reloaded.protects(scope: "A", campaignId: "c"))
    }

    func testNamespaceSweepDatesFilesWithImplausibleTimesAndExpiresThemOneTtlLater() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let beforeSync = root.appendingPathComponent(String(repeating: "a", count: 64) + ".json")
        let ahead = root.appendingPathComponent(String(repeating: "b", count: 64) + ".json")
        let old = root.appendingPathComponent(String(repeating: "c", count: 64) + ".json")
        let current = root.appendingPathComponent(String(repeating: "d", count: 64) + ".json")
        let early = Date(timeIntervalSince1970: -1_000_000)
        for (file, modified) in [(beforeSync, early), (ahead, synced.addingTimeInterval(3600)),
                                 (old, synced.addingTimeInterval(-604_801)), (current, synced)] {
            try Data("[]".utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        }
        func modified(_ file: URL) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        }
        _ = VisibleImpressionStore(fileURL: current, now: { self.unset }, scheduleMaintenance: { $0() })
        XCTAssertEqual(modified(beforeSync), early) // no sweep before the clock is set
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        _ = VisibleImpressionStore(fileURL: current, now: { self.synced }, scheduleMaintenance: { $0() })
        XCTAssertEqual(modified(beforeSync), synced) // dated, kept this time
        XCTAssertEqual(modified(ahead), synced)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        let later = synced.addingTimeInterval(604_801)
        _ = VisibleImpressionStore(fileURL: current, now: { later }, scheduleMaintenance: { $0() })
        XCTAssertFalse(FileManager.default.fileExists(atPath: beforeSync.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ahead.path))
    }

    func testFailedRestampWriteIsRetriedByTheNextPrune() throws {
        let url = temporaryURL()
        let directory = url.deletingLastPathComponent()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        var time = unset
        let store = VisibleImpressionStore(fileURL: url, now: { time })
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: ["url"], createdAt: unset))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        time = synced
        do { try store.prune(); XCTFail("The write must fail in a read-only directory") } catch {}
        XCTAssertEqual(store.entries.first?.createdAt, synced) // kept in memory
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        time = synced.addingTimeInterval(60)
        try store.prune()
        let onDisk = try storedCreatedAt(url)
        XCTAssertEqual(onDisk, [synced])
    }

    func testPlausibleClockStillClampsFutureAndAgesNormally() throws {
        let url = temporaryURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let future = synced.addingTimeInterval(3600)
        var time = future
        let seed = VisibleImpressionStore(fileURL: url, now: { time })
        try seed.insert(.init(id: UUID(), scope: "A", campaignId: "c", contentId: "event", urls: ["url"], createdAt: future))
        time = synced
        let store = VisibleImpressionStore(fileURL: url, now: { time })
        XCTAssertEqual(store.entries.first?.createdAt, synced)
        try store.insert(.init(id: UUID(), scope: "A", campaignId: "ahead", contentId: "event", urls: ["ahead"], createdAt: future))
        XCTAssertEqual(store.entries.first { $0.campaignId == "ahead" }?.createdAt, synced)
        time = synced.addingTimeInterval(86_399)
        XCTAssertTrue(store.protects(scope: "A", campaignId: "c"))
        time = synced.addingTimeInterval(86_400)
        XCTAssertFalse(store.protects(scope: "A", campaignId: "c"))
        XCTAssertTrue(store.contains(scope: "A", campaignId: "c"))
        time = synced.addingTimeInterval(604_800)
        XCTAssertTrue(store.entries.isEmpty)
    }
}
