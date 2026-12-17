import XCTest
@testable import GravitySDK

final class EngagementRetryTransportTests: XCTestCase {
    func testTimeoutAfterSendRetriesOnlyFailedURLsAndPreservesAcknowledgedURLs() async {
        RetryEngagementProtocol.reset { request, count in
            switch request.url!.path {
            case "/timeout": return count == 1 ? .failure(URLError(.timedOut)) : .success(200)
            case "/bad": return .success(503)
            default: return .success(200)
            }
        }
        let repo = repository()
        defer { repo.invalidateAndCancel() }
        let clock = EngagementRetryClock()
        do {
            try await repo.trackEngagementEvent(urls: ["good", "bad", "after", "timeout", "good"].map { "http://127.0.0.1/" + $0 },
                                                apiKey: "captured", retry: clock.retry)
            XCTFail("One URL exhausted its retries")
        } catch { XCTAssertTrue(NetworkError.diagnosticText(error).contains("503")) }
        let requests = RetryEngagementProtocol.requests.values
        XCTAssertEqual(requests.filter { $0.url?.path == "/good" }.count, 1)
        XCTAssertEqual(requests.filter { $0.url?.path == "/after" }.count, 1)
        XCTAssertEqual(requests.filter { $0.url?.path == "/bad" }.count, 4)
        XCTAssertEqual(requests.filter { $0.url?.path == "/timeout" }.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer captured" })
    }

    func testDurableDeliveryUsesOneGETPerOwnScheduledAttempt() async throws {
        RetryEngagementProtocol.reset { _, _ in .success(503) }
        let repo = repository()
        defer { repo.invalidateAndCancel() }
        do { try await repo.trackVisibleImpressionAttempt(url: "http://127.0.0.1/direct", apiKey: "visible"); XCTFail("Must fail") }
        catch {}
        XCTAssertEqual(RetryEngagementProtocol.requests.values.count, 1)
        let fixture = TemporarySDKFixture()
        let store = VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("durable.json"))
        try store.insert(.init(id: UUID(), scope: "showing", campaignId: "c", contentId: "content", urls: ["http://127.0.0.1/durable"]))
        let pauses = TestRequestRecorder<UInt64>()
        let delivery = VisibleImpressionDelivery(send: { try await repo.trackVisibleImpressionAttempt(url: $0, apiKey: "visible") },
            retryable: EngagementTransport.isRetryable, sleep: { pauses.append($0) }, store: store)
        await delivery.resumePending()
        XCTAssertEqual(RetryEngagementProtocol.requests.values.filter { $0.url?.path == "/durable" }.count, 3)
        XCTAssertEqual(pauses.values, [250_000_000, 1_000_000_000])
        XCTAssertEqual(store.entries.count, 1)
        await delivery.stop()
    }

    @MainActor func testSDKVisibleSenderKeepsActorScheduleWithoutNestedEngagementRetries() async throws {
        let fixture = TemporarySDKFixture(apiKey: "visible-key")
        let server = try RecordingServer(); try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        server.setResponseHandler { _ in .init(json: [:], status: 503) }
        // Do not start its monitor/outbox: this isolates the SDK's actual visible sender.
        let sdk = GravitySDK(apiKey: fixture.apiKey, section: fixture.section, gravityEventCallback: nil,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil,
            visibleImpressionStore: VisibleImpressionStore(fileURL: fixture.root.appendingPathComponent("visible.json")))
        let result = await sdk.visibleImpressionDelivery.deliver(urls: [server.url + "/visible"])
        XCTAssertFalse(result)
        XCTAssertEqual(server.recorded.count, 3)
        XCTAssertTrue(server.recorded.allSatisfy { $0.headers["authorization"] == "Bearer visible-key" })
    }

    private func repository() -> GravityRepository {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RetryEngagementProtocol.self]
        return GravityRepository(urlSession: URLSession(configuration: config), errorEndpoint: URL(string: "http://127.0.0.1/error")!)
    }
}

private final class RetryEngagementProtocol: URLProtocol {
    static let requests = TestRequestRecorder<URLRequest>()
    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]
    private static var response: (URLRequest, Int) -> Result<Int, URLError> = { _, _ in .success(200) }
    static func reset(_ next: @escaping (URLRequest, Int) -> Result<Int, URLError>) {
        lock.lock(); defer { lock.unlock() }
        counts = [:]; response = next
        requests.reset()
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let path = request.url!.path
        Self.counts[path, default: 0] += 1
        let result = Self.response(request, Self.counts[path]!)
        Self.requests.append(request)
        Self.lock.unlock()
        switch result {
        case .failure(let error): client?.urlProtocol(self, didFailWithError: error)
        case .success(let status):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
