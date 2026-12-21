import Foundation
import XCTest
@testable import GravitySDK

/// `.gravitySDKRequestSucceeded` means "an online Gravity API request answered": `/visit`,
/// `/choose` and an online `/event`. A 2xx from sdk-sentry, a WRIMP or engagement request or
/// a queued delivery must not wake the queue, or a report about a failure (or a background
/// impression) would lift the network pause and empty the queue without its pace.
final class SentryNoWakeTests: XCTestCase {
    private let page = PageContext(type: .other, data: [], location: "/sentry-no-wake")
    private let body = Data(#"{"data":[],"user":{"uid":"known","ses":"known-session"}}"#.utf8)

    private func startServer() async throws -> RecordingServer {
        let server = try RecordingServer()
        try await server.start()
        server.setResponseHandler { _ in .init(json: ["campaigns": []]) }
        return server
    }

    private func repository(_ server: RecordingServer) -> GravityRepository {
        GravityRepository(urlSession: URLSession(configuration: .ephemeral),
                          errorEndpoint: URL(string: server.url + "/error")!)
    }

    /// Counts posts made while `action` runs. The post is synchronous inside the request
    /// (observer without a queue), so the count is final when `action` returns.
    private func posts(during action: () async throws -> Void) async rethrows -> Int {
        let posts = TestRequestRecorder<Int>()
        let observer = NotificationCenter.default.addObserver(forName: .gravitySDKRequestSucceeded,
            object: nil, queue: nil) { _ in posts.append(1) }
        defer { NotificationCenter.default.removeObserver(observer) }
        try await action()
        return posts.values.count
    }

    func testSentrySuccessDoesNotPostRequestSucceeded() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let server = try await startServer()
        defer { server.stop() }
        let repo = repository(server)
        defer { repo.invalidateAndCancel() }
        let count = await posts {
            await repo.sendErrorMessage(message: "[Probe] sentry success", stacktrace: "")
        }
        XCTAssertEqual(server.recorded.map(\.path), ["/error"], "control: the report reached sdk-sentry")
        XCTAssertEqual(count, 0)
    }

    func testVisitSuccessPostsRequestSucceeded() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let server = try await startServer()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let repo = repository(server)
        defer { repo.invalidateAndCancel() }
        let count = await posts {
            _ = await repo.visit(pageContext: page, options: Options(), customerUser: nil)
        }
        XCTAssertEqual(server.recorded.map(\.path), ["/visit"])
        XCTAssertEqual(count, 1)
    }

    func testEngagementSuccessDoesNotPostRequestSucceeded() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let server = try await startServer()
        defer { server.stop() }
        let repo = repository(server)
        defer { repo.invalidateAndCancel() }
        let count = try await posts {
            try await repo.trackEngagementEvent(urls: [server.url + "/wrimp", server.url + "/engagement"], apiKey: "k")
        }
        XCTAssertEqual(Set(server.recorded.map(\.path)), ["/wrimp", "/engagement"], "control: both requests answered 2xx")
        XCTAssertEqual(count, 0)
    }

    // MARK: - The started queue

    /// Starts a queue without a path monitor (no first `pathUpdate`) and a timer that never
    /// fires, puts it into a network pause with one online send, runs `action`, then waits
    /// until every scheduled wake-up has finished. Returns the sends made and the entries left.
    private func sendsAfterNetworkPause(_ action: () async throws -> Void) async throws -> (sends: Int, pending: Int) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sender = ScriptedSender([.failure(URLError(.notConnectedToInternet))], fallback: .success(.ok()))
        let queue = OfflineEventQueue(fileURL: root.appendingPathComponent("events.json"),
            retrySleep: { _ in try await Task.sleep(nanoseconds: endlessPause) }, monitorFactory: { nil },
            send: { try await sender.send($0) })
        await queue.start()
        _ = await queue.submit(body: body, generation: queue.generationToken())
        let paused = await sender.count
        XCTAssertEqual(paused, 1, "setup: the online send failed and paused the queue")
        do { try await action() } catch { await queue.stop(); throw error }
        let deadline = Date().addingTimeInterval(10)
        while !(await queue.isIdleForTests()) {
            guard Date() < deadline else { XCTFail("the queue never became idle"); break }
            await Task.yield()
        }
        let pending = await queue.pendingCount()
        let sends = await sender.count
        await queue.stop()
        return (sends, pending)
    }

    func testSentrySuccessDoesNotLiftNetworkPause() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let server = try await startServer()
        defer { server.stop() }
        let repo = repository(server)
        defer { repo.invalidateAndCancel() }
        let result = try await sendsAfterNetworkPause {
            await repo.sendErrorMessage(message: "[Probe] sentry success during pause", stacktrace: "")
        }
        XCTAssertEqual(server.recorded.map(\.path), ["/error"], "control: the report reached sdk-sentry")
        XCTAssertEqual(result.sends, 1, "a sdk-sentry 2xx must not resend the paused event")
        XCTAssertEqual(result.pending, 1)
    }

    func testEngagementSuccessDoesNotLiftNetworkPause() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let server = try await startServer()
        defer { server.stop() }
        let repo = repository(server)
        defer { repo.invalidateAndCancel() }
        let result = try await sendsAfterNetworkPause {
            try await repo.trackEngagementEvent(urls: [server.url + "/wrimp"], apiKey: "k")
        }
        XCTAssertEqual(server.recorded.map(\.path), ["/wrimp"], "control: the impression answered 2xx")
        XCTAssertEqual(result.sends, 1, "a WRIMP or engagement 2xx must not resend the paused event")
        XCTAssertEqual(result.pending, 1)
    }

    /// Control for the harness above: a Gravity API answer does lift the network pause.
    func testVisitSuccessLiftsNetworkPause() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        await sdk.offlineEventQueue.stop()
        let server = try await startServer()
        defer { server.stop() }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        let repo = repository(server)
        defer { repo.invalidateAndCancel() }
        let result = try await sendsAfterNetworkPause {
            _ = await repo.visit(pageContext: page, options: Options(), customerUser: nil)
        }
        XCTAssertEqual(result.sends, 2, "an online /visit 2xx resends the event paused by the network")
        XCTAssertEqual(result.pending, 0)
    }
}
