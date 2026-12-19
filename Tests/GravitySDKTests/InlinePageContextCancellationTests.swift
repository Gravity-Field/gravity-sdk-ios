import XCTest
@testable import GravitySDK

@MainActor final class InlinePageContextCancellationTests: XCTestCase {
    func testPageContextChangesDuringMountedLoadsDoNotFreezeMainThread() async throws {
        // A blocked main thread cannot run XCTest's ordinary timeout cleanup.
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            if finished.wait(timeout: .now() + 15) == .timedOut {
                fatalError("Mounted inline page-context cancellation exceeded 15 seconds")
            }
        }
        defer { finished.signal() }
        let fixture = TemporarySDKFixture()
        let server = try RecordingServer()
        try await server.start()
        let sdk = fixture.initialize(proxyUrl: server.url)
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.setUser(userId: "local", sessionId: "session")
        server.setResponseHandler { request in
            guard request.path == "/choose" else { return .init(json: [:]) }
            let content: [String: Any] = ["contentId": "inline", "deliveryMethod": "inline", "contentType": "native",
                "variables": ["frameUI": ["container": ["style": ["size": ["height": 30]]]],
                              "elements": [["type": "text", "text": "Inline"]]]]
            let variation: [String: Any] = ["campaignId": "c", "variationId": "v", "experienceId": "e",
                                          "decisionId": "d", "contents": [content]]
            return .init(json: ["data": [["payload": [variation]]]])
        }
        let window = UIWindow(frame: UIScreen.main.bounds)
        let host = UIViewController()
        var views = [GravityInlineView]()
        for index in 0..<20 {
            let view = GravityInlineView(selector: "inline-\(index % 5)")
            view.initialize(pageContext: PageContext(type: .other, data: [], location: "/initial"))
            view.frame = CGRect(x: 0, y: CGFloat(index * 30), width: 300, height: 30)
            host.view.addSubview(view)
            views.append(view)
        }
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        // Repeatedly cancel mounted loads while loopback choose responses complete.
        let deadline = Date().addingTimeInterval(5)
        var changes = 0
        while Date() < deadline {
            changes += 1
            for view in views {
                view.initialize(pageContext: PageContext(type: .other, data: [], location: "/page/\(changes)"))
            }
            try await Task.sleep(nanoseconds: UInt64(changes % 4) * 10_000_000)
        }
        XCTAssertGreaterThan(changes, 1)
        XCTAssertTrue(server.recorded.contains { $0.path == "/choose" })
    }
}
