import XCTest
@testable import GravitySDK

@MainActor final class PlaceholderVisitConfigurationTests: XCTestCase {
    private enum Caller: CaseIterable { case task, publicView, repository }
    private let page = PageContext(type: .other, data: [], location: "/placeholder-visit")

    private func visit(_ caller: Caller, placeholder: GravitySDK, server: RecordingServer) async throws {
        switch caller {
        case .task: await placeholder.trackViewTask(pageContext: page)?.value
        case .publicView:
            placeholder.trackView(pageContext: page)
            _ = await server.waitFor(1, timeout: 1)
        case .repository:
            _ = await GravityRepository.instance.visit(pageContext: page, options: Options(), customerUser: nil)
        }
    }

    func testPlaceholderVisitCallersUseCurrentConfigurationAfterEachInitialize() async throws {
        for caller in Caller.allCases {
            let placeholder = GravitySDK.makeUninitializedPlaceholder()
            let first = TemporarySDKFixture(apiKey: "current-A", section: "section-A")
            let second = TemporarySDKFixture(apiKey: "current-B", section: "section-B")
            let a = try RecordingServer(), b = try RecordingServer()
            try await a.start(); try await b.start()
            defer { a.stop(); b.stop(); withExtendedLifetime(first) {}; withExtendedLifetime(second) {} }
            for (fixture, server) in [(first, a), (second, b)] {
                let sdk = fixture.initialize()
                sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
                sdk.setUser(userId: "current", sessionId: "session")
                if caller == .task || caller == .publicView {
                    placeholder.setUser(userId: "placeholder-user", sessionId: "placeholder-session")
                }
                try await visit(caller, placeholder: placeholder, server: server)
                let visits = server.recorded.filter { $0.path == "/visit" }
                XCTAssertEqual(visits.count, 1, "\(caller)")
                XCTAssertEqual(visits.first?.body["sec"] as? String, fixture.section, "\(caller)")
                XCTAssertEqual(visits.first?.headers["authorization"], "Bearer " + fixture.apiKey, "\(caller)")
                if caller == .task || caller == .publicView {
                    XCTAssertEqual((visits.first?.body["user"] as? [String: Any])?["custom"] as? String, "placeholder-user")
                    XCTAssertEqual((visits.first?.body["user"] as? [String: Any])?["ses"] as? String, "placeholder-session")
                }
            }
            XCTAssertEqual(a.recorded.filter { $0.path == "/visit" }.count, 1)
            XCTAssertFalse(placeholder.hasOfflineEventQueueForTests)
        }
    }

    func testPlaceholderNoShowCallsReturnNilWithoutSending() async throws {
        let placeholder = GravitySDK.makeUninitializedPlaceholder()
        let fixture = TemporarySDKFixture(apiKey: "current-key", section: "current-section")
        let sdk = fixture.initialize()
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        sdk.setUser(userId: "current-user", sessionId: "current-session")
        placeholder.setUser(userId: "caller-user", sessionId: "caller-session")
        let visit = try await placeholder.trackViewNoShow(pageContext: page)
        let event = try await placeholder.triggerEventNoShow(events: [], pageContext: page)
        XCTAssertNil(visit)
        XCTAssertNil(event)
        XCTAssertTrue(server.recorded.isEmpty, "A held placeholder does not forward either NoShow API")
        XCTAssertFalse(placeholder.hasOfflineEventQueueForTests)
    }

    func testPlaceholderVisitAlreadyWaitingKeepsConfigurationItStartedWith() async throws {
        let placeholder = GravitySDK.makeUninitializedPlaceholder()
        let first = TemporarySDKFixture(apiKey: "waiting-A", section: "waiting-A")
        let second = TemporarySDKFixture(apiKey: "waiting-B", section: "waiting-B")
        let a = try RecordingServer(), b = try RecordingServer()
        try await a.start(); try await b.start()
        defer { a.stop(); b.stop(); withExtendedLifetime(first) {}; withExtendedLifetime(second) {} }
        let sdk = first.initialize()
        try await sdk.resetUser()
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: a.url)
        let sessions = GravityRepository.instance.sessionManager
        let startup = try await sessions.beginRequest(customUser: nil, generation: sessions.generation)
        defer { sessions.finish(startup) }
        let task = Task {
            await placeholder.trackViewTask(pageContext: page)?.value
        }
        let deadline = Date().addingTimeInterval(1)
        while sessions.parkedRequestCount == 0, Date() < deadline { await Task.yield() }
        XCTAssertEqual(sessions.parkedRequestCount, 1)
        let replacement = second.initialize()
        replacement.setOptions(options: nil, contentSettings: nil, proxyUrl: b.url)
        try sessions.accept(User(uid: "local", ses: "session"), for: startup)
        sessions.finish(startup)
        await task.value
        XCTAssertEqual(a.recorded.filter { $0.path == "/visit" }.count, 1)
        XCTAssertEqual(a.recorded.first?.body["sec"] as? String, "waiting-A")
        XCTAssertEqual(a.recorded.first?.headers["authorization"], "Bearer waiting-A")
        XCTAssertTrue(b.recorded.isEmpty)
    }
}
