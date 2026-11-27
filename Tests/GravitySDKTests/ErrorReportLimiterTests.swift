import XCTest
@testable import GravitySDK

final class ErrorReportLimiterTests: XCTestCase {
    private let visit503 = "[Repository] visit failed: POST https://h/v2/visit -> 503"

    func testSameTypeAdmittedOncePerLaunch() {
        var t: TimeInterval = 0
        let l = ErrorReportLimiter(now: { t })
        let p = l.begin(message: visit503, stacktrace: "a")!
        l.complete(p, outcome: .delivered)
        t = 3_600
        XCTAssertNil(l.begin(message: visit503, stacktrace: "b"))
    }

    func testFiveHundredsShareOneTypeButFourHundredIsSeparate() {
        let l = ErrorReportLimiter(now: { 0 })
        let p = l.begin(message: visit503, stacktrace: "")!
        l.complete(p, outcome: .delivered)
        XCTAssertNil(l.begin(message: "[Repository] visit failed: POST https://h/v2/visit -> 500", stacktrace: ""))
        XCTAssertNotNil(l.begin(message: "[Repository] visit failed: POST https://h/v2/visit -> 400", stacktrace: ""))
    }

    func testFingerprintNormalizesIdsDigitsAndStatus() {
        XCTAssertEqual(ErrorReportLimiter.fingerprint(for:
            "[EventQueue] x 123e4567-e89b-12d3-a456-426614174000 deadbeef12 URLError(-1009) -> 503 HTTP 404"),
            "[EventQueue] x <id> <id> URLError(-#) -> 5xx HTTP 4xx")
    }

    func testFingerprintCollapsesObjectAddresses() {
        // Swift/ObjC descriptions carry a per-object address: `<Foo: 0x600003a1c2e0>`.
        XCTAssertEqual(ErrorReportLimiter.fingerprint(for: "[P] <GravitySDK.Foo: 0x600003a1c2e0> failed"),
                       ErrorReportLimiter.fingerprint(for: "[P] <GravitySDK.Foo: 0x7fb1d2c04a10> failed"))
        XCTAssertEqual(ErrorReportLimiter.fingerprint(for: "[P] <Foo: 0x600003a1c2e0>"), "[P] <Foo: <id>>")
    }

    func testFingerprintKeepsStatusClassOfDefaultMethodAndRedirects() {
        // `NetworkError.httpError` without method/url renders as `HTTP  -> 302`.
        XCTAssertEqual(ErrorReportLimiter.fingerprint(for: "[Repository] event failed: HTTP  -> 302"),
                       "[Repository] event failed: HTTP  -> 3xx")
        XCTAssertEqual(ErrorReportLimiter.fingerprint(for: "dropped: HTTP 429, HTTP 400"), "dropped: HTTP 4xx, HTTP 4xx")
    }

    func testFingerprintPreservesAnAlreadyClassifiedStatus() {
        XCTAssertEqual(ErrorReportLimiter.fingerprint(for: "HTTP 3xx, HTTP 307 -> 4xx -> 404"),
                       "HTTP 3xx, HTTP 3xx -> 4xx -> 4xx")
    }

    func testStackIsNotPartOfTheType() {
        let l = ErrorReportLimiter(now: { 0 })
        l.complete(l.begin(message: "m", stacktrace: "one")!, outcome: .delivered)
        XCTAssertNil(l.begin(message: "m", stacktrace: "two"))
    }

    func testRetryableOutcomeFreesTypeFinalKeepsIt() {
        let l = ErrorReportLimiter(now: { 0 })
        l.complete(l.begin(message: "retry", stacktrace: "")!, outcome: .retryable)
        let again = l.begin(message: "retry", stacktrace: "")
        XCTAssertNotNil(again)
        l.complete(again!, outcome: .final)
        XCTAssertNil(l.begin(message: "retry", stacktrace: ""))
    }

    func testStaleCompletionDoesNotReleaseANewerPermit() {
        let l = ErrorReportLimiter(now: { 0 })
        let first = l.begin(message: "m", stacktrace: "")!
        l.complete(first, outcome: .retryable)
        let second = l.begin(message: "m", stacktrace: "")!
        l.complete(first, outcome: .retryable)
        XCTAssertNil(l.begin(message: "m", stacktrace: ""), "a double completion must not free the in-flight retry")
        l.complete(second, outcome: .delivered)
        XCTAssertNil(l.begin(message: "m", stacktrace: ""))
    }

    func testMinuteBudgetStillTen() {
        var t: TimeInterval = 0
        let l = ErrorReportLimiter(now: { t })
        let permits = (0..<11).compactMap { i -> ErrorReportLimiter.Permit? in
            let p = l.begin(message: "type-\(Character(UnicodeScalar(97 + i)!))", stacktrace: "")
            if let p { l.complete(p, outcome: .delivered) }
            return p
        }
        XCTAssertEqual(permits.count, 10)
        t = 60
        XCTAssertNotNil(l.begin(message: "type-k", stacktrace: ""))
    }

    func testMaxLaunchTypesBoundsMemory() {
        var t: TimeInterval = 0
        let l = ErrorReportLimiter(maxLaunchTypes: 2, now: { t })
        l.complete(l.begin(message: "a", stacktrace: "")!, outcome: .delivered)
        l.complete(l.begin(message: "b", stacktrace: "")!, outcome: .final)
        t = 120
        XCTAssertNil(l.begin(message: "c", stacktrace: ""))
    }

    // MARK: - Wire

    private func repository(_ server: RecordingServer, limiter: ErrorReportLimiter = ErrorReportLimiter()) -> GravityRepository {
        GravityRepository(urlSession: URLSession(configuration: .ephemeral), errorReportLimiter: limiter,
                          errorEndpoint: URL(string: server.url + "/error")!)
    }

    func testSentry4xxIsFinalAnd5xxRetryable() async throws {
        let fixture = TemporarySDKFixture()
        fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }

        server.setResponseHandler { _ in .init(json: [:], status: 400) }
        let refused = repository(server)
        await refused.sendErrorMessage(message: "final", stacktrace: "")
        await refused.sendErrorMessage(message: "final", stacktrace: "")
        XCTAssertEqual(server.recorded.count, 1)
        XCTAssertEqual(server.recorded.first?.path, "/error")

        server.reset()
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        let failing = repository(server)
        await failing.sendErrorMessage(message: "final", stacktrace: "")
        await failing.sendErrorMessage(message: "final", stacktrace: "")
        XCTAssertEqual(server.recorded.count, 2)
        withExtendedLifetime(fixture) {}
    }

    func testSentryRedirectAndThrottlingAreRetryable() async throws {
        let fixture = TemporarySDKFixture()
        fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        for status in [304, 408, 429] {
            server.reset()
            server.setResponseHandler { _ in .init(json: [:], status: status) }
            let repo = repository(server)
            await repo.sendErrorMessage(message: "retry", stacktrace: "")
            await repo.sendErrorMessage(message: "retry", stacktrace: "")
            XCTAssertEqual(server.recorded.count, 2, "HTTP \(status) must leave the type free")
        }
        withExtendedLifetime(fixture) {}
    }

    func testSentryNetworkFailureFreesTypeWithinMinuteBudget() async throws {
        let fixture = TemporarySDKFixture()
        fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        server.setResponseHandler { _ in .init(json: [:], disconnect: true) }
        let repo = repository(server, limiter: ErrorReportLimiter(now: { 0 }))
        for _ in 0..<12 { await repo.sendErrorMessage(message: "offline", stacktrace: "") }
        XCTAssertEqual(server.recorded.count, 10)
        withExtendedLifetime(fixture) {}
    }

    func testWarningLevelOnWire() async throws {
        let fixture = TemporarySDKFixture()
        fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let repo = repository(server)
        GravityLogger.w("P", "m", repository: repo)
        let requests = await server.waitFor(1)
        XCTAssertEqual(requests.first?.body["level"] as? String, "warning")
        XCTAssertEqual(requests.first?.body["message"] as? String, "[P] m")
        withExtendedLifetime(fixture) {}
    }

    func testErrorLevelAndExtraOnWire() async throws {
        let fixture = TemporarySDKFixture()
        fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        await repository(server).sendErrorMessage(message: "m", stacktrace: "s",
                                                  extra: ["url": "https://u:SECRET@h/p?token=1"])
        let body = try XCTUnwrap(server.recorded.first?.body)
        XCTAssertEqual(body["level"] as? String, "error")
        XCTAssertEqual(body["stacktrace"] as? String, "s")
        XCTAssertEqual((body["extra"] as? [String: String])?["url"], "https://h/p")
        withExtendedLifetime(fixture) {}
    }

    func testResetErrorReportsForTestsForgetsLaunchTypes() async throws {
        let fixture = TemporarySDKFixture()
        fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let repo = repository(server)
        await repo.sendErrorMessage(message: "once", stacktrace: "")
        await repo.sendErrorMessage(message: "once", stacktrace: "")
        XCTAssertEqual(server.recorded.count, 1)
        repo.resetErrorReportsForTests()
        await repo.sendErrorMessage(message: "once", stacktrace: "")
        XCTAssertEqual(server.recorded.count, 2)
        withExtendedLifetime(fixture) {}
    }
}
