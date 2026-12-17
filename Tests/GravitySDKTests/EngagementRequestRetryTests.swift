import XCTest
@testable import GravitySDK

@MainActor final class EngagementRequestRetryTests: XCTestCase {
    func testEachURLRetriesIndependentlyAndKeepsFirstAttemptCredentialsAfterInitialize() async throws {
        let first = TemporarySDKFixture(apiKey: "first-key", section: "first")
        let replacement = TemporarySDKFixture(apiKey: "next-key", section: "next")
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(first) {}; withExtendedLifetime(replacement) {} }
        let repo = GravityRepository(urlSession: .shared)
        first.initialize(repository: repo)
        let attempts = TestRequestRecorder<String>()
        server.setResponseHandler { request in
            attempts.append(request.path)
            return .init(json: [:], status: request.path == "/flaky" && attempts.values.filter { $0 == "/flaky" }.count == 1 ? 503 : 200)
        }
        let task = Task {
            do { try await repo.trackEngagementEvent(urls: [server.url + "/good", server.url + "/flaky", server.url + "/after"]) }
            catch { XCTFail("Transient engagement failure must retry: \(error)") }
        }
        _ = await server.waitFor(3, timeout: 2)
        replacement.initialize()
        await task.value
        XCTAssertEqual(server.recorded.filter { $0.path == "/good" }.count, 1)
        XCTAssertEqual(server.recorded.filter { $0.path == "/flaky" }.count, 2)
        XCTAssertEqual(server.recorded.filter { $0.path == "/after" }.count, 1)
        XCTAssertTrue(server.recorded.allSatisfy { $0.headers["authorization"] == "Bearer first-key" })
    }
}
