import XCTest
import UIKit
@testable import GravitySDK

/// A queue timer the test fires by hand: each sleep records its length and returns once
/// `fire()` is called after it began (or throws when cancelled).
private final class TimerGate: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = 0
    private var requested: [UInt64] = []
    var requests: [UInt64] { lock.lock(); defer { lock.unlock() }; return requested }
    func fire() { lock.lock(); fired += 1; lock.unlock() }
    func sleep(_ nanos: UInt64) async throws {
        let start: Int = { lock.lock(); defer { lock.unlock() }; requested.append(nanos); return fired }()
        while ({ lock.lock(); defer { lock.unlock() }; return fired }()) == start {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }
}

/// Row 18: in the background the queue arms no timer, a pass stops after the send under way and
/// a pass begun there (a flush, a wake-up) makes one send; a pause keeps its end on the
/// monotonic clock, which runs while the device sleeps, and the return waits for what is left.
final class OfflineQueueBackgroundTests: XCTestCase {
    private var root: URL!
    private var file: URL { root.appendingPathComponent("events.json") }
    private let clocks = TestClocks()
    private let page = PageContext(type: .other, data: [], location: "/background")

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ count: Int) throws {
        let entries = (0..<count).map { OfflineEventQueue.Entry(id: UUID(), createdAt: clocks.wall, body: eventBody("e\($0)")) }
        try JSONEncoder().encode(entries).write(to: file)
    }

    private func queue(_ send: @escaping OfflineEventQueue.Sender,
                       retrySleep: @escaping @Sendable (UInt64) async throws -> Void = { _ in try await Task.sleep(nanoseconds: endlessPause) })
        -> OfflineEventQueue {
        let clocks = clocks
        return OfflineEventQueue(fileURL: file, now: { clocks.wall }, jitter: { 0.5 }, retrySleep: retrySleep,
            clock: { clocks.mono }, monitorFactory: { nil }, paceSleep: { _ in }, send: send)
    }

    private func waitIdle(_ queue: OfflineEventQueue) async {
        let deadline = Date().addingTimeInterval(10)
        while !(await queue.isIdleForTests()) {
            guard Date() < deadline else { XCTFail("the queue never became idle"); return }
            await Task.yield()
        }
    }

    func testBackgroundStopsTimerAndKeepsPauseEnd() async throws {
        try write(1)
        let gate = TimerGate()
        let sender = ScriptedSender([.success(.status(503))], fallback: .success(.ok()))
        let q = queue({ try await sender.send($0) }, retrySleep: { try await gate.sleep($0) })
        await q.start()
        await waitIdle(q)
        var sends = await sender.count
        XCTAssertEqual(sends, 1, "setup: 503 at mono 1000 starts a 5 s server pause")
        var timer = await q.hasRetryTimerForTests
        XCTAssertTrue(timer)
        await q.setForeground(false)
        timer = await q.hasRetryTimerForTests
        XCTAssertFalse(timer, "no queue timer runs in the background")
        let background = await q.isForegroundForTests
        XCTAssertFalse(background)
        clocks.advance(3)
        await q.setForeground(true)
        sends = await sender.count
        XCTAssertEqual(sends, 1, "the return waits for what is left of the server pause")
        timer = await q.hasRetryTimerForTests
        XCTAssertTrue(timer)
        // The cancelled 5 s timer may record its sleep late; the new one is for the 2 s left.
        await eventually("the timer is armed for the 2 s left") { gate.requests.contains(2_000_000_000) }
        clocks.advance(2)
        gate.fire()
        await eventually { await sender.count == 2 }
        await waitIdle(q)
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 0)
        await q.stop()
    }

    func testBackgroundDuringFlushStopsAfterCurrentEntry() async throws {
        try write(500)
        let holder = QueueHolder()
        let sender = ScriptedSender()
        let q = queue { entry in
            let response = try await sender.send(entry)
            if await sender.count == 3 { await holder.value?.setForeground(false) }
            return response
        }
        holder.value = q
        // The host's flush, in the foreground; the app leaves during the third send.
        await q.flush()
        var sends = await sender.count
        XCTAssertEqual(sends, 3, "the pass stops after the send under way")
        var pending = await q.pendingCount()
        XCTAssertEqual(pending, 497)
        // Started in the background now: its look is a wake-up, one send, and no timer.
        await q.start(foreground: false)
        sends = await sender.count
        XCTAssertEqual(sends, 4)
        let timer = await q.hasRetryTimerForTests
        XCTAssertFalse(timer)
        let resume = Task { await q.setForeground(true) }
        await eventually { await sender.count > 4 }
        await resume.value
        pending = await q.pendingCount()
        XCTAssertEqual(pending, 0, "the return resumes the paced delivery of the rest")
        await q.stop()
    }

    func testBackgroundFlushSendsOneEntry() async throws {
        try write(3)
        let sender = ScriptedSender()
        let q = queue { try await sender.send($0) }
        await q.start(foreground: false)
        await waitIdle(q)
        var sends = await sender.count
        XCTAssertEqual(sends, 1, "the start in the background is a wake-up: one send")
        await q.flush()
        sends = await sender.count
        XCTAssertEqual(sends, 2, "a flush in the background sends one entry and returns")
        await waitIdle(q)
        let timer = await q.hasRetryTimerForTests
        XCTAssertFalse(timer)
        sends = await sender.count
        XCTAssertEqual(sends, 2, "a delivery wakes nothing")
        await q.stop()
    }

    func testWakeUpInBackgroundSendsOneEntry() async throws {
        try write(3)
        let sender = ScriptedSender([.failure(URLError(.notConnectedToInternet))], fallback: .success(.ok()))
        let q = queue { try await sender.send($0) }
        await q.start(foreground: false)
        await waitIdle(q)
        var sends = await sender.count
        XCTAssertEqual(sends, 1, "setup: a network failure pauses the queue")
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .network)
        await q.requestSucceeded()
        await waitIdle(q)
        sends = await sender.count
        XCTAssertEqual(sends, 2, "a successful online request ends the network pause: one send in the background")
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 2)
        await q.stop()
    }

    func testOnlineFailureInBackgroundArmsNoTimer() async throws {
        let sender = ScriptedSender([.success(.status(503))], fallback: .success(.ok()))
        let q = queue { try await sender.send($0) }
        await q.start(foreground: false)
        _ = await q.submit(body: eventBody(), generation: q.generationToken())
        await waitIdle(q)
        let timer = await q.hasRetryTimerForTests
        XCTAssertFalse(timer)
        let pending = await q.pendingCount()
        XCTAssertEqual(pending, 1)
        await q.stop()
    }

    func testPauseEndsOnContinuousClockAfterSleep() async throws {
        try write(1)
        let sender = ScriptedSender([.success(.status(503))], fallback: .success(.ok()))
        let q = queue { try await sender.send($0) }
        await q.start()
        await waitIdle(q)
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .server, "setup: a 5 s server pause")
        await q.setForeground(false)
        // The device slept for 15 minutes: the monotonic clock ran on, the wall clock did not move.
        clocks.mono += 900
        await q.setForeground(true)
        let sends = await sender.count
        XCTAssertEqual(sends, 2, "the pause ended during the sleep: the return sends at once")
        await q.stop()
    }

    func testOnlyChangesCount() async throws {
        try write(1)
        let sender = ScriptedSender([.failure(URLError(.notConnectedToInternet))], fallback: .success(.ok()))
        let q = queue { try await sender.send($0) }
        await q.start()
        await waitIdle(q)
        await q.setForeground(true)
        let sends = await sender.count
        XCTAssertEqual(sends, 1, "foreground again is no return: the network pause stays")
        let kind = await q.pauseKindForTests()
        XCTAssertEqual(kind, .network)
        await q.stop()
    }

    func testNotificationDuringInitialReadWins() async throws {
        let sender = ScriptedSender()
        let q = queue { try await sender.send($0) }
        // The app became active between the observers and the read of a stale state.
        await q.start(initialForeground: {
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            return false
        })
        await waitIdle(q)
        let foreground = await q.isForegroundForTests
        XCTAssertTrue(foreground, "a lifecycle notification after the observers beats the state read before it")
        await q.stop()
    }

    func testStartedQueueFollowsApplicationNotifications() async throws {
        let q = queue { _ in .ok() }
        await q.start()
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await waitIdle(q)
        var foreground = await q.isForegroundForTests
        XCTAssertFalse(foreground)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await waitIdle(q)
        foreground = await q.isForegroundForTests
        XCTAssertTrue(foreground, "didBecomeActive brings the queue back too (a launch whose first state read said background)")
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await waitIdle(q)
        foreground = await q.isForegroundForTests
        XCTAssertTrue(foreground)
        await q.stop()
    }

    // MARK: - SDK

    func testSdkForwardsApplicationStateNotifications() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await GravitySDK.waitForDeliveryTransitionForTests()
        defer { NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil) }
        let q = sdk.offlineEventQueue
        var foreground = await q.isForegroundForTests
        XCTAssertTrue(foreground)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await waitIdle(q)
        foreground = await q.isForegroundForTests
        XCTAssertFalse(foreground)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await waitIdle(q)
        foreground = await q.isForegroundForTests
        XCTAssertTrue(foreground)
        await q.stop()
    }

    func testSdkStartsQueueInTheInitialApplicationState() async throws {
        let previousForeground = GravitySDK.initialForegroundForTests
        GravitySDK.initialForegroundForTests = false
        defer { GravitySDK.initialForegroundForTests = previousForeground }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VisibleImpressionStore(fileURL: root.appendingPathComponent("queue.json"))
        let sdk = GravitySDK(apiKey: "bg", section: "bg", gravityEventCallback: nil,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil, visibleImpressionStore: store)
        sdk.offlineEventQueue = EventQueueRegistry.makeQueue(fileURL: root.appendingPathComponent("events.json"), apiKey: "bg")
        GravitySDK.initialize(sdk)
        await GravitySDK.waitForDeliveryTransitionForTests()
        let foreground = await sdk.offlineEventQueue.isForegroundForTests
        XCTAssertFalse(foreground)
        await sdk.offlineEventQueue.stop()
    }

    /// The real client: three queued events, the app in the background, `flushQueue` sends
    /// exactly one `/event`, and neither its delivery nor anything else wakes the queue again.
    func testRealClientBackgroundFlushSendsExactlyOneEvent() async throws {
        let fixture = TemporarySDKFixture(apiKey: "background-wire", section: "background-wire")
        let sdk = fixture.initialize()
        await GravitySDK.waitForDeliveryTransitionForTests()
        defer { NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil) }
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "bg-user", sessionId: "bg-session")
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        for index in 0..<3 {
            _ = try await sdk.triggerEventNoShow(events: [CustomEvent(type: "bg", name: "bg-\(index)")], pageContext: page)
        }
        let queued = await sdk.pendingDeliveries()
        XCTAssertEqual(queued, 3, "setup: three online 503s are queued")
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await waitIdle(sdk.offlineEventQueue)
        server.reset()
        server.setResponseHandler { _ in .init(json: ["campaigns": []]) }
        await sdk.flushQueue()
        await waitIdle(sdk.offlineEventQueue)
        try await Task.sleep(nanoseconds: 300_000_000)
        await waitIdle(sdk.offlineEventQueue)
        XCTAssertEqual(server.recorded.filter { $0.path == "/event" }.count, 1)
        let pending = await sdk.pendingDeliveries()
        XCTAssertEqual(pending, 2)
        let timer = await sdk.offlineEventQueue.hasRetryTimerForTests
        XCTAssertFalse(timer)
        await sdk.offlineEventQueue.stop()
    }
}

private final class QueueHolder: @unchecked Sendable { weak var value: OfflineEventQueue? }
