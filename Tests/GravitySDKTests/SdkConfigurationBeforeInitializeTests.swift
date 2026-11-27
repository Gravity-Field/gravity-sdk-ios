import XCTest
@testable import GravitySDK

final class SdkConfigurationBeforeInitializeTests: XCTestCase {
    private var fixture: TemporarySDKFixture!
    private var server: RecordingServer!
    private let page = PageContext(type: .other, data: [], location: "/configuration")

    override func setUp() async throws {
        fixture = TemporarySDKFixture(apiKey: "configuration", section: "configuration")
        server = try RecordingServer()
        try await server.start()
    }

    override func tearDown() async throws {
        await GravitySDK.waitForDeliveryTransitionForTests()
        if GravitySDK.isInitialized { await GravitySDK.instance.offlineEventQueue.stop() }
        GravitySDK.instance.setOptions(options: nil, contentSettings: nil, proxyUrl: nil)
        server.stop()
        fixture = nil
    }

    func testAProxySetBeforeInitializeReceivesFirstQueuedSend() async throws {
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        let entry = OfflineEventQueue.Entry(id: UUID(), createdAt: Date(), body: eventBody("stored"))
        try JSONEncoder().encode([entry]).write(to: fixture.root.appendingPathComponent("events.json"))
        let saved = GravitySDK.makeUninitializedPlaceholder()
        saved.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url + "/v2")
        XCTAssertFalse(saved.hasOfflineEventQueueForTests)
        fixture.initialize()
        await GravitySDK.waitForDeliveryTransitionForTests()
        await eventually { self.server.recorded.contains { $0.path == "/v2/event" } }
        XCTAssertEqual(server.recorded.map(\.path), ["/v2/event"])
        XCTAssertEqual(server.recorded.first?.body as? NSDictionary,
                       try JSONSerialization.jsonObject(with: entry.body) as? NSDictionary)
    }

    func testNilProxyBeforeInitializeMeansDirectAndReplacesAllOptions() async throws {
        let saved = GravitySDK.makeUninitializedPlaceholder()
        saved.setOptions(options: Options(isReturnCounter: true),
            contentSettings: ContentSettings(skusOnly: true, fields: ["sku"]), proxyUrl: server.url)
        saved.setOptions(options: nil, contentSettings: nil, proxyUrl: nil)
        let sdk = fixture.initialize()
        XCTAssertEqual(GravityRepository.instance.eventEndpoint, "https://evs-01.gravityfield.ai/v2/event")
        // Change only the route so the request can be inspected locally.
        sdk.proxyUrl = server.url
        await assertChoose(counter: false, skusOnly: false, fields: nil)
    }

    func testRepeatedInitializeKeepsOptionsAndContentSettings() async throws {
        let first = fixture.initialize()
        first.setOptions(options: Options(isReturnCounter: true),
            contentSettings: ContentSettings(skusOnly: true, fields: ["sku"]), proxyUrl: server.url)
        fixture.initialize()
        fixture.initialize()
        await assertChoose(counter: true, skusOnly: true, fields: ["sku"])
    }

    func testInstanceReferenceSavedBeforeInitializeWorksAfter() async throws {
        let saved = GravitySDK.makeUninitializedPlaceholder()
        let current = fixture.initialize()
        saved.setOptions(options: Options(isReturnCounter: true),
            contentSettings: ContentSettings(skusOnly: true, fields: ["saved"]), proxyUrl: server.url)
        XCTAssertEqual(current.proxyUrl, server.url)
        XCTAssertFalse(saved.hasOfflineEventQueueForTests)
        await assertChoose(counter: true, skusOnly: true, fields: ["saved"])
    }

    func testConcurrentSetOptionsDuringInitializeIsNotLost() async throws {
        let previous = fixture.initialize()
        await GravitySDK.waitForDeliveryTransitionForTests()
        await previous.offlineEventQueue.stop()
        let saved = GravitySDK.makeUninitializedPlaceholder()
        saved.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url + "/initial")
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        try JSONEncoder().encode([OfflineEventQueue.Entry(id: UUID(), createdAt: Date(), body: eventBody("concurrent"))])
            .write(to: fixture.root.appendingPathComponent("concurrent.json"))
        let next = GravitySDK(apiKey: fixture.apiKey + "-next", section: fixture.section,
            gravityEventCallback: nil, productViewBuilder: nil, productFilter: nil, uiSettings: nil,
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("next-wrimp.json")))
        let queue = EventQueueRegistry.makeQueue(fileURL: fixture.root.appendingPathComponent("concurrent.json"), apiKey: next.apiKey)
        next.offlineEventQueue = queue
        let beforeInitialize = queue.configurationToken()
        let gateLocked = DispatchSemaphore(value: 0)
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            if index == 0 {
                gateLocked.wait()
                GravitySDK.initialize(next)
            } else {
                previous.presentationGate.scoped {
                    gateLocked.signal()
                    // Hold initialize just before publication: its key-change marker confirms
                    // it has reached the old instance's gate without adding a production hook.
                    let marked = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                        queue.configurationToken() != beforeInitialize
                    }, object: nil)
                    XCTAssertEqual(XCTWaiter.wait(for: [marked], timeout: 2), .completed)
                    for iteration in 0..<200 {
                        let proxy = iteration.isMultiple(of: 2) ? self.server.url + "/alternate" : self.server.url
                        saved.setOptions(options: Options(isReturnCounter: true),
                            contentSettings: ContentSettings(skusOnly: true, fields: ["last"]), proxyUrl: proxy)
                    }
                }
            }
        }
        XCTAssertTrue(GravitySDK.instance === next)
        XCTAssertFalse(queue.routeChanged(server.url), "initialize records the last write, not the starting route")
        let afterInitialize = queue.configurationToken()
        next.setOptions(options: Options(isReturnCounter: true),
            contentSettings: ContentSettings(skusOnly: true, fields: ["last"]), proxyUrl: server.url)
        XCTAssertEqual(queue.configurationToken(), afterInitialize, "setting the same route must not end another pause")
        await GravitySDK.waitForDeliveryTransitionForTests()
        await eventually { self.server.recorded.contains { $0.path == "/event" } }
        XCTAssertEqual(server.recorded.filter { $0.path == "/event" }.count, 1)
        XCTAssertEqual(GravitySDK.instance.proxyUrl, server.url)
        let config = SdkConfiguration.shared.snapshot
        XCTAssertTrue(config.options.isReturnCounter)
        XCTAssertTrue(config.contentSettings.skusOnly)
        XCTAssertEqual(config.contentSettings.fields, ["last"])
        await assertChoose(counter: true, skusOnly: true, fields: ["last"])
    }

    func testFixtureRestoresProcessConfigurationAfterOptionsChanges() async throws {
        let before = SdkConfiguration.shared.snapshot
        var nested: TemporarySDKFixture? = TemporarySDKFixture()
        let sdk = nested!.initialize()
        sdk.setOptions(options: Options(isReturnCounter: !before.options.isReturnCounter),
            contentSettings: ContentSettings(skusOnly: !before.contentSettings.skusOnly, fields: ["fixture-only"]),
            proxyUrl: server.url + "/fixture-only")
        SdkConfiguration.shared.update { $0.errorReportingEnabled = !before.errorReportingEnabled }
        await GravitySDK.waitForDeliveryTransitionForTests()
        await sdk.offlineEventQueue.stop()
        nested = nil
        let after = SdkConfiguration.shared.snapshot
        XCTAssertEqual(after.options.isReturnCounter, before.options.isReturnCounter)
        XCTAssertEqual(after.contentSettings.skusOnly, before.contentSettings.skusOnly)
        XCTAssertEqual(after.contentSettings.fields, before.contentSettings.fields)
        XCTAssertEqual(after.proxyUrl, before.proxyUrl)
        XCTAssertEqual(after.errorReportingEnabled, before.errorReportingEnabled)
    }

    func testOlderFixtureReleasedLateDoesNotOverwriteCurrentConfiguration() async throws {
        let before = SdkConfiguration.shared.snapshot
        var older: TemporarySDKFixture? = TemporarySDKFixture()
        let first = older!.initialize()
        first.setOptions(options: nil, contentSettings: ContentSettings(fields: ["older"]), proxyUrl: server.url + "/older")
        var newer: TemporarySDKFixture? = TemporarySDKFixture()
        let second = newer!.initialize()
        second.setOptions(options: Options(isReturnCounter: !before.options.isReturnCounter),
            contentSettings: ContentSettings(skusOnly: !before.contentSettings.skusOnly, fields: ["newer"]),
            proxyUrl: server.url + "/newer")
        SdkConfiguration.shared.update { $0.errorReportingEnabled = !before.errorReportingEnabled }
        await GravitySDK.waitForDeliveryTransitionForTests()
        await first.offlineEventQueue.stop()
        await second.offlineEventQueue.stop()
        older = nil
        let current = SdkConfiguration.shared.snapshot
        XCTAssertEqual(current.proxyUrl, server.url + "/newer", "late cleanup must not reset the newer fixture's route")
        XCTAssertEqual(current.contentSettings.fields, ["newer"])
        XCTAssertEqual(current.errorReportingEnabled, !before.errorReportingEnabled)
        newer = nil
        let after = SdkConfiguration.shared.snapshot
        XCTAssertEqual(after.options.isReturnCounter, before.options.isReturnCounter)
        XCTAssertEqual(after.contentSettings.skusOnly, before.contentSettings.skusOnly)
        XCTAssertEqual(after.contentSettings.fields, before.contentSettings.fields)
        XCTAssertEqual(after.proxyUrl, before.proxyUrl)
        XCTAssertEqual(after.errorReportingEnabled, before.errorReportingEnabled)
    }

    private func assertChoose(counter: Bool, skusOnly: Bool, fields: [String]?,
                              file: StaticString = #filePath, line: UInt = #line) async {
        _ = await GravitySDK.instance.getContentBySelector(selector: "settings", pageContext: page)
        let request = server.recorded.last { $0.path == "/choose" }
        XCTAssertNotNil(request, file: file, line: line)
        let options = request?.body["options"] as? [String: Any]
        let data = (request?.body["data"] as? [[String: Any]])?.first
        let content = data?["option"] as? [String: Any]
        XCTAssertEqual(options?["isReturnCounter"] as? Bool, counter, file: file, line: line)
        XCTAssertEqual(content?["skusOnly"] as? Bool, skusOnly, file: file, line: line)
        XCTAssertEqual(content?["fields"] as? [String], fields, file: file, line: line)
    }
}
