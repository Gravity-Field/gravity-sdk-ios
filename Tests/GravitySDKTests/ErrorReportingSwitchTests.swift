import XCTest
@testable import GravitySDK

final class ErrorReportingSwitchTests: XCTestCase {
    private var fixture: TemporarySDKFixture!
    private var server: RecordingServer!
    private var repository: GravityRepository!
    private var previous: SdkConfigurationSnapshot!
    private let limiterReads = TestRequestRecorder<Void>()

    override func setUp() async throws {
        previous = SdkConfiguration.shared.snapshot
        fixture = TemporarySDKFixture()
        server = try RecordingServer()
        try await server.start()
        let reads = limiterReads
        repository = GravityRepository(urlSession: URLSession(configuration: .ephemeral),
            errorReportLimiter: ErrorReportLimiter(now: { reads.append(()); return 1000 }),
            errorEndpoint: URL(string: server.url + "/error")!)
        server.setResponseHandler { _ in .init(json: [:]) }
    }

    override func tearDown() async throws {
        await GravitySDK.waitForDeliveryTransitionForTests()
        if GravitySDK.isInitialized { await GravitySDK.instance.offlineEventQueue.stop() }
        GravitySDK.instance.logListener = nil
        SdkConfiguration.shared.update { $0 = previous }
        repository.invalidateAndCancel()
        server.stop()
        fixture = nil
    }

    func testDisabledLoggerGenericAndTlsStayLocalAndSpendNoBudget() async throws {
        GravitySDK.instance.errorReportingEnabled = false
        let sdk = fixture.initialize()
        let logs = TestRequestRecorder<String>()
        sdk.logListener = { _, message in logs.append(message) }
        let noRequest = expectation(description: "disabled diagnostics make no HTTP request")
        noRequest.isInverted = true
        noRequest.assertForOverFulfill = false
        server.observeRequests { _ in noRequest.fulfill() }
        GravityLogger.e("Fixture", "unrelated startup diagnostic", sendToBack: false)
        GravityLogger.e("Switch", "generic failure", NSError(domain: "switch", code: 1), repository: repository)
        GravityLogger.e("Switch", "certificate failure", URLError(.serverCertificateUntrusted), repository: repository)
        await fulfillment(of: [noRequest], timeout: 0.2)
        XCTAssertEqual(logs.values.filter { $0.contains("[Switch]") }.count, 2, "local logs remain enabled")
        XCTAssertTrue(server.recorded.isEmpty)
        XCTAssertTrue(limiterReads.values.isEmpty)
        server.observeRequests(nil)

        GravitySDK.instance.errorReportingEnabled = true
        // The same TLS type was not taken while reporting was disabled.
        await repository.reportEventQueue(.tls)?.value
        XCTAssertEqual(server.recorded.count, 1)
        XCTAssertEqual(server.recorded.first?.body["level"] as? String, "warning")
    }

    func testDisabledQueueAndDirectReportsReturnBeforeLimiter() async throws {
        GravitySDK.instance.errorReportingEnabled = false
        fixture.initialize()
        await repository.reportEventQueue(.unreadable(lost: 1, futureVersion: 0))?.value
        await repository.sendErrorMessage(message: "[Switch] direct failure", stacktrace: "")
        XCTAssertTrue(server.recorded.isEmpty)
        XCTAssertTrue(limiterReads.values.isEmpty)

        GravitySDK.instance.errorReportingEnabled = true
        await repository.reportEventQueue(.unreadable(lost: 1, futureVersion: 0))?.value
        await repository.sendErrorMessage(message: "[Switch] direct failure", stacktrace: "")
        XCTAssertEqual(server.recorded.count, 2, "each type can send after enabling, without buffered duplicates")
    }

    func testDisabledReportsDoNotSpendMinuteBudget() async throws {
        fixture.initialize()
        GravitySDK.instance.errorReportingEnabled = false
        let types = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "juliet"]
        for type in types { await repository.sendErrorMessage(message: "[Switch] \(type)", stacktrace: "") }
        XCTAssertTrue(server.recorded.isEmpty)
        XCTAssertTrue(limiterReads.values.isEmpty)
        GravitySDK.instance.errorReportingEnabled = true
        for type in types { await repository.sendErrorMessage(message: "[Switch] \(type)", stacktrace: "") }
        XCTAssertEqual(server.recorded.count, 10, "the full minute budget remains available")
    }

    func testSwitchSetBeforeInitializeSurvivesRepeatedInitializeAndSetOptions() async throws {
        let saved = GravitySDK.makeUninitializedPlaceholder()
        XCTAssertTrue(saved.errorReportingEnabled, "reporting is enabled by default")
        saved.errorReportingEnabled = false
        fixture.initialize()
        fixture.initialize()
        GravitySDK.instance.setOptions(options: nil, contentSettings: nil, proxyUrl: nil)
        XCTAssertFalse(GravitySDK.instance.errorReportingEnabled)
        XCTAssertFalse(saved.errorReportingEnabled)
        XCTAssertFalse(saved.hasOfflineEventQueueForTests)
        await repository.reportEventQueue(.unreadable(lost: 1, futureVersion: 0))?.value
        XCTAssertTrue(server.recorded.isEmpty, "the direct queue path respects a pre-initialize setting")
        XCTAssertTrue(limiterReads.values.isEmpty)
        saved.errorReportingEnabled = true
        await repository.reportEventQueue(.unreadable(lost: 1, futureVersion: 0))?.value
        XCTAssertEqual(server.recorded.count, 1)
    }

    func testReportRaisedWhileEnabledChecksSwitchAgainBeforeTransport() async throws {
        let sdk = fixture.initialize()
        sdk.errorReportingEnabled = true
        // A host turns reporting off during local logging, before the background send begins.
        sdk.logListener = { _, _ in GravitySDK.instance.errorReportingEnabled = false }
        await repository.reportEventQueue(.unreadable(lost: 1, futureVersion: 0))?.value
        XCTAssertFalse(sdk.errorReportingEnabled)
        XCTAssertTrue(server.recorded.isEmpty)
        XCTAssertTrue(limiterReads.values.isEmpty)
    }
}
