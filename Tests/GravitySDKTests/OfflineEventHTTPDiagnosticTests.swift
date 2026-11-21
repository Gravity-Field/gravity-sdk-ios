import XCTest
@testable import GravitySDK

final class OfflineEventHTTPDiagnosticTests: XCTestCase {
    @MainActor func testQueuedEventRetainsReleaseHTTPDiagnosticsAndEndpointOnRejection() async throws {
        let fixture = TemporarySDKFixture(apiKey: "API-KEY-SECRET")
        let sdk = fixture.initialize()
        let messages = TestRequestRecorder<String>()
        let oldLevel = GravityLogger.logLevel
        GravityLogger.configure(.debug)
        sdk.logListener = { _, text in messages.append(text) }
        defer { sdk.logListener = nil; GravityLogger.configure(oldLevel) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OfflineEventRejectionProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let repository = GravityRepository(urlSession: session)
        defer { repository.invalidateAndCancel() }
        // The address comes from proxyUrl at send time; its credentials never reach logs.
        sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: "https://user:AUTH-SECRET@example.test")
        let entry = OfflineEventQueue.Entry(id: UUID(), createdAt: Date(),
            body: Data(#"{"user":{"uid":"USER-SECRET"},"data":[]}"#.utf8))
        let response = try await repository.sendQueuedEvent(entry, apiKey: "API-KEY-SECRET")
        XCTAssertEqual(response.status, 403, "a rejection is returned as a response, not thrown")
        let logs = messages.values.filter { $0.hasPrefix("[HTTP]") }.joined(separator: "\n")
        for retained in ["POST", "403", "https://example.test/event"] { XCTAssertTrue(logs.contains(retained)) }
        for removed in ["SECRET", "Authorization", "Content-Length", "BODY", "COMMON HEADERS"] {
            XCTAssertFalse(logs.contains(removed), removed)
        }
        await sdk.offlineEventQueue.stop()
    }
}

private final class OfflineEventRejectionProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: "HTTP/1.1",
            headerFields: ["X-Authorization": "HEADER-SECRET"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("BODY-SECRET".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
