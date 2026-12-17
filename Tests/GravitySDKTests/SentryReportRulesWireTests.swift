import Foundation
import XCTest
@testable import GravitySDK

/// Sentry rules 1–2 on the wire: network failures, HTTP 499 and 404 on `/choose` send no
/// report, TLS sends one warning per launch, and one failure gives one report across layers.
final class SentryReportRulesWireTests: XCTestCase {
    private let page = PageContext(type: .other, data: [], location: "/sentry-rules")
    private let sentinel = "[Sentinel] reports settled"
    private let tlsWarning = "[Network.tls] TLS handshake failed"

    override func setUp() {
        super.setUp()
        // Repository and facade report through `GravityRepository.instance`, whose report
        // types are remembered for the whole test process.
        GravityRepository.instance.resetErrorReportsForTests()
        TLSFailureProtocol.reset()
    }

    /// Background reports are fire-and-forget: send a sentinel after the calls under test,
    /// wait for it, then give earlier sends a moment so a stray report cannot slip past.
    private func settle(_ reports: GuardedReports) async {
        GravityLogger.e("Sentinel", "reports settled")
        await reports.waitUntil { $0.contains(self.sentinel) }
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    /// Reports about this test's server (its address is in every diagnostic) plus the constant
    /// TLS warning; reports of other suites are ignored.
    private func sent(_ reports: GuardedReports, _ server: RecordingServer) -> [String] {
        reports.values.filter { $0.contains(server.url + "/") || $0 == tlsWarning }
    }

    private func startServer(_ fixture: TemporarySDKFixture) async throws -> RecordingServer {
        let server = try RecordingServer()
        try await server.start()
        fixture.initialize()
        GravitySDK.instance.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
        return server
    }

    private func visit(_ repository: GravityRepository = .instance) async -> CampaignIdsResponse? {
        await repository.visit(pageContext: page, options: Options(), customerUser: nil)
    }

    func testVisitNetworkFailureSendsNoReport() async throws {
        let fixture = TemporarySDKFixture()
        let server = try await startServer(fixture)
        defer { server.stop() }
        server.setResponseHandler { request in
            request.path.hasSuffix("/visit") ? .init(json: [:], disconnect: true) : .init(json: [:])
        }
        let reports = GuardedReports()
        defer { reports.stop() }
        for _ in 0..<2 { _ = await visit() }
        await settle(reports)
        XCTAssertGreaterThanOrEqual(server.recorded.filter { $0.path.hasSuffix("/visit") }.count, 2)
        XCTAssertEqual(sent(reports, server), [])
    }

    func testTooltipImpressionNetworkFailureSendsNoReport() async throws {
        let fixture = TemporarySDKFixture()
        let server = try await startServer(fixture)
        defer { server.stop() }
        server.setResponseHandler { request in
            .init(json: [:], disconnect: request.path == "/tooltip-impression")
        }
        let logged = expectation(description: "tooltip transport failure settled")
        let sdk = GravitySDK.instance
        sdk.logListener = { _, message in
            if message.contains("Tooltip tracking failed") { logged.fulfill() }
        }
        defer { sdk.logListener = nil }
        let reports = GuardedReports()
        defer { reports.stop() }
        let content = CampaignContent(contentId: "tooltip-network", deliveryMethod: .tooltip,
            contentType: "native", step: nil,
            variables: Variables(onImpression: ContentActionModel(action: .impression)),
            events: [Event(type: .impression, urls: [server.url + "/tooltip-impression"])])
        sdk.tooltipImpression(content, Campaign())
        await fulfillment(of: [logged], timeout: 12)
        await settle(reports)
        XCTAssertGreaterThanOrEqual(server.recorded.filter { $0.path == "/tooltip-impression" }.count, 4)
        XCTAssertEqual(sent(reports, server), [])
    }

    func testVisit500SendsExactlyOneReport() async throws {
        let fixture = TemporarySDKFixture()
        let server = try await startServer(fixture)
        defer { server.stop() }
        server.setResponseHandler { request in
            .init(json: ["secret": "RESPONSE_BODY_SECRET"], status: request.path.hasSuffix("/visit") ? 500 : 200)
        }
        let reports = GuardedReports()
        defer { reports.stop() }
        for _ in 0..<3 { _ = await visit() }
        await settle(reports)
        let messages = sent(reports, server)
        XCTAssertEqual(messages.count, 1, "\(messages)")
        let message = try XCTUnwrap(messages.first)
        XCTAssertTrue(message.hasPrefix("[Repository] visit failed: POST"), message)
        XCTAssertTrue(message.contains("-> 500"), message)
        XCTAssertFalse(message.contains("RESPONSE_BODY_SECRET"))
    }

    func testChoose404SendsNoReport() async throws {
        let fixture = TemporarySDKFixture()
        let server = try await startServer(fixture)
        defer { server.stop() }
        server.setResponseHandler { request in
            .init(json: [:], status: request.path.hasSuffix("/choose") ? 404 : 200)
        }
        let reports = GuardedReports()
        defer { reports.stop() }
        let repository = GravityRepository.instance
        _ = await repository.chooseBySelectorWithDetails(selector: "s", options: Options(),
            contentSettings: ContentSettings(), pageContext: page)
        _ = await repository.chooseByCampaignIdWithDetails(campaignId: "c", options: Options(),
            contentSettings: ContentSettings(), pageContext: page)
        _ = await repository.chooseByGroup(group: "g", options: Options(),
            contentSettings: ContentSettings(), pageContext: page)
        // 499 is a client-closed request, not an SDK error.
        server.setResponseHandler { request in .init(json: [:], status: request.path.hasSuffix("/visit") ? 499 : 200) }
        _ = await visit()
        await settle(reports)
        XCTAssertEqual(server.recorded.filter { $0.path.hasSuffix("/choose") }.count, 3)
        XCTAssertEqual(server.recorded.filter { $0.path.hasSuffix("/visit") }.count, 1)
        XCTAssertEqual(sent(reports, server), [])
    }

    /// The batched public entry points follow the same rules as the direct lookups.
    func testBatchedChoose404AndNetworkFailureSendNoReport() async throws {
        let fixture = TemporarySDKFixture()
        let server = try await startServer(fixture)
        defer { server.stop() }
        let reports = GuardedReports()
        defer { reports.stop() }
        let sdk = GravitySDK.instance
        server.setResponseHandler { request in
            .init(json: [:], status: request.path.hasSuffix("/choose") ? 404 : 200)
        }
        async let missingSelector = sdk.getContentBySelector(selector: "s", pageContext: page)
        async let missingCampaign = sdk.getContentByCampaignId("c", page)
        _ = await (missingSelector, missingCampaign)
        server.setResponseHandler { request in .init(json: [:], disconnect: request.path.hasSuffix("/choose")) }
        _ = await sdk.getContentBySelector(selector: "offline", pageContext: page)
        await settle(reports)
        XCTAssertGreaterThanOrEqual(server.recorded.filter { $0.path.hasSuffix("/choose") }.count, 2)
        XCTAssertEqual(sent(reports, server), [])
    }

    func testBatchedChoose404LogsCampaignMissAtInfo() async throws {
        let fixture = TemporarySDKFixture()
        let server = try await startServer(fixture)
        defer { server.stop() }
        server.setResponseHandler { _ in .init(json: [:], status: 404) }
        let sdk = GravitySDK.instance
        sdk.setUser(userId: "known", sessionId: "known-session")
        let savedLevel = GravityLogger.logLevel
        GravityLogger.configure(.info)
        defer { GravityLogger.configure(savedLevel); sdk.setLogListener(nil) }
        let logs = TestRequestRecorder<(LogLevel, String)>()
        sdk.setLogListener { level, message in logs.append((level, message)) }
        let selector = await sdk.getContentBySelector(selector: "missing-selector", pageContext: page)
        let campaign = await sdk.getContentByCampaignId("missing-campaign", page)
        XCTAssertNil(selector)
        XCTAssertNil(campaign)
        let repository = logs.values.filter { $0.1.hasPrefix("[Repository]") }
        XCTAssertEqual(repository.map { $0.0 }, [.info, .info])
        XCTAssertEqual(repository.map { $0.1 }, [
            "[Repository] No campaign for selector missing-selector (HTTP 404)",
            "[Repository] No campaign for campaignId missing-campaign (HTTP 404)",
        ])
    }

    func testChoose404LogsCampaignMissAtInfoForEveryLookup() async throws {
        let fixture = TemporarySDKFixture()
        let server = try await startServer(fixture)
        defer { server.stop() }
        server.setResponseHandler { _ in .init(json: [:], status: 404) }
        let sdk = GravitySDK.instance
        sdk.setUser(userId: "known", sessionId: "known-session")
        let savedLevel = GravityLogger.logLevel
        GravityLogger.configure(.info)
        defer { GravityLogger.configure(savedLevel); sdk.setLogListener(nil) }
        let logs = TestRequestRecorder<(LogLevel, String)>()
        sdk.setLogListener { level, message in logs.append((level, message)) }
        let repository = GravityRepository.instance
        let selector = await repository.chooseBySelectorWithDetails(selector: "missing-selector", options: Options(),
            contentSettings: ContentSettings(), pageContext: page)
        let campaign = await repository.chooseByCampaignIdWithDetails(campaignId: "missing-campaign", options: Options(),
            contentSettings: ContentSettings(), pageContext: page)
        let group = await repository.chooseByGroup(group: "missing-group", options: Options(),
            contentSettings: ContentSettings(), pageContext: page)
        XCTAssertNil(selector)
        XCTAssertNil(campaign)
        XCTAssertNil(group)
        let recorded = logs.values
        XCTAssertEqual(recorded.map { $0.0 }, [.info, .info, .info])
        XCTAssertEqual(recorded.map { $0.1 }, [
            "[Repository] No campaign for selector missing-selector (HTTP 404)",
            "[Repository] No campaign for campaignId missing-campaign (HTTP 404)",
            "[Repository] No campaign for group missing-group (HTTP 404)",
        ])
    }

    func testChooseNon404FailureRemainsAnErrorForEveryLookup() async throws {
        let fixture = TemporarySDKFixture()
        let server = try await startServer(fixture)
        defer { server.stop() }
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        let sdk = GravitySDK.instance
        sdk.setUser(userId: "known", sessionId: "known-session")
        let savedLevel = GravityLogger.logLevel
        GravityLogger.configure(.info)
        defer { GravityLogger.configure(savedLevel); sdk.setLogListener(nil) }
        let logs = TestRequestRecorder<(LogLevel, String)>()
        sdk.setLogListener { level, message in logs.append((level, message)) }
        let reports = GuardedReports()
        defer { reports.stop() }
        let repository = GravityRepository.instance
        let selector = await repository.chooseBySelectorWithDetails(selector: "s", options: Options(),
            contentSettings: ContentSettings(), pageContext: page)
        let campaign = await repository.chooseByCampaignIdWithDetails(campaignId: "c", options: Options(),
            contentSettings: ContentSettings(), pageContext: page)
        let group = await repository.chooseByGroup(group: "g", options: Options(),
            contentSettings: ContentSettings(), pageContext: page)
        XCTAssertNil(selector)
        XCTAssertNil(campaign)
        XCTAssertNil(group)
        let failures = logs.values.filter { $0.1.hasPrefix("[Repository] choose") }
        XCTAssertEqual(failures.map { $0.0 }, [.error, .error, .error])
        XCTAssertTrue(failures.allSatisfy { $0.1.contains("-> 503") })
        XCTAssertFalse(logs.values.contains { $0.1.hasPrefix("[Repository] No campaign") })
        await settle(reports)
    }

    func testTlsFailureReportsOneWarningPerLaunch() async throws {
        let fixture = TemporarySDKFixture()
        let server = try await startServer(fixture)
        defer { server.stop() }
        let configuration = URLSessionConfiguration.default
        configuration.protocolClasses = [TLSFailureProtocol.self] + (configuration.protocolClasses ?? [])
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let repository = GravityRepository(urlSession: session)
        let reports = GuardedReports()
        defer { reports.stop() }
        for _ in 0..<3 { _ = await visit(repository) }
        await settle(reports)
        XCTAssertEqual(TLSFailureProtocol.count, 3)
        XCTAssertEqual(sent(reports, server), [tlsWarning])
    }

    /// The TLS warning itself, on the wire of a report endpoint.
    func testTlsWarningCarriesWarningLevelAndNoStack() async throws {
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop() }
        let repository = GravityRepository(urlSession: URLSession(configuration: .ephemeral),
                                           errorEndpoint: URL(string: server.url + "/error")!)
        let certificate = NetworkError.transportError(code: URLError.Code.serverCertificateHasUnknownRoot.rawValue,
                                                      method: "POST", url: "https://h/v2/visit?secret=1")
        GravityLogger.e("Repository", "visit failed", certificate, repository: repository)
        let first = await server.waitFor(1)
        GravityLogger.w("ContentEvent", "Engagement delivery failed", URLError(.serverCertificateUntrusted), repository: repository)
        GravityLogger.e("Sentinel", "reports settled", repository: repository)
        _ = await server.waitFor(2)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(first.first?.path, "/error")
        let reports = server.recorded.map(\.body).filter { $0["message"] as? String != sentinel }
        XCTAssertEqual(reports.count, 1, "\(reports)")
        XCTAssertEqual(reports.first?["message"] as? String, "[Network.tls] TLS handshake failed")
        XCTAssertEqual(reports.first?["level"] as? String, "warning")
        XCTAssertEqual(reports.first?["stacktrace"] as? String, "")
    }

    func testEngagementNetworkFailureIsNotReported() async throws {
        let fixture = TemporarySDKFixture()
        let server = try await startServer(fixture)
        defer { server.stop() }
        server.setResponseHandler { request in
            switch request.path {
            case "/engagement-lost": return .init(json: [:], disconnect: true)
            case "/engagement-500": return .init(json: [:], status: 500)
            default: return .init(json: [:])
            }
        }
        let reports = GuardedReports()
        defer { reports.stop() }
        let campaign = Campaign(payload: [CampaignVariation(campaignId: "c", experienceId: "e", variationId: "v", decisionId: "d")])
        func content(_ path: String) -> CampaignContent {
            CampaignContent(contentId: path, deliveryMethod: .modal, contentType: "native", step: 0,
                variables: Variables(onLoad: ContentActionModel(action: .load)),
                events: [Event(type: .load, urls: [server.url + path])])
        }
        // The dropped connection is still logged locally; wait for that before the control.
        let localFailure = expectation(description: "network failure logged locally")
        localFailure.assertForOverFulfill = false
        GravitySDK.instance.logListener = { _, message in
            if message.hasPrefix("[ContentEvent] Engagement delivery failed - Error:"),
               message.contains("/engagement-lost") { localFailure.fulfill() }
        }
        defer { GravitySDK.instance.logListener = nil }
        ContentEventService.instance.sendContentLoaded(content("/engagement-lost"), campaign, callbackTrackingEvent: false)
        await fulfillment(of: [localFailure], timeout: 12)
        // Positive control: a server failure of the same call is reported.
        ContentEventService.instance.sendContentLoaded(content("/engagement-500"), campaign, callbackTrackingEvent: false)
        await reports.waitUntil(timeout: 12) { $0.contains { $0.contains(server.url + "/engagement-500") } }
        await settle(reports)
        // URLSession itself may repeat an idempotent GET after a dropped connection.
        XCTAssertGreaterThanOrEqual(server.recorded.filter { $0.path == "/engagement-lost" }.count, 4)
        XCTAssertEqual(server.recorded.filter { $0.path == "/engagement-500" }.count, 4)
        let messages = sent(reports, server)
        XCTAssertEqual(messages.count, 1, "\(messages)")
        XCTAssertTrue(messages.first?.hasPrefix("[ContentEvent] Engagement delivery failed: GET") == true, "\(messages)")
        XCTAssertTrue(messages.first?.contains("/engagement-500 -> 500") == true, "\(messages)")
    }

    @MainActor func testTrackViewVisit500ReportsOnlyRepositoryType() async throws {
        let fixture = TemporarySDKFixture()
        let server = try await startServer(fixture)
        defer { server.stop() }
        server.setResponseHandler { request in .init(json: [:], status: request.path.hasSuffix("/visit") ? 500 : 200) }
        let reports = GuardedReports()
        defer { reports.stop() }
        await GravitySDK.instance.trackViewTask(pageContext: page)?.value
        await settle(reports)
        let messages = sent(reports, server)
        XCTAssertEqual(messages.count, 1, "\(messages)")
        XCTAssertTrue(messages.first?.hasPrefix("[Repository] visit failed: POST") == true, "\(messages)")
        // The facade's own type may carry no address, so look at every intercepted report.
        XCTAssertFalse(reports.values.contains { $0.hasPrefix("[SDK] trackView error") })
        withExtendedLifetime(fixture) {}
    }
}

/// Reports of `GravityRepository.instance` stop at the test network guard, which announces them.
private final class GuardedReports: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(
            forName: Notification.Name("GravityTestNetworkGuardBlocked"), object: nil, queue: nil
        ) { [weak self] note in
            guard let self, let message = note.userInfo?["message"] as? String, !message.isEmpty else { return }
            self.lock.lock(); self.messages.append(message); self.lock.unlock()
        }
    }

    var values: [String] { lock.lock(); defer { lock.unlock() }; return messages }

    func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping ([String]) -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, !condition(values) { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    func stop() { if let observer { NotificationCenter.default.removeObserver(observer) } }
}

/// Fails every `/visit` request with a certificate error, as a failed TLS handshake does.
final class TLSFailureProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var started = 0
    static var count: Int { lock.lock(); defer { lock.unlock() }; return started }
    static func reset() { lock.lock(); started = 0; lock.unlock() }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.path.hasSuffix("/visit") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); Self.started += 1; Self.lock.unlock()
        client?.urlProtocol(self, didFailWithError: URLError(.serverCertificateUntrusted))
    }
    override func stopLoading() {}
}
