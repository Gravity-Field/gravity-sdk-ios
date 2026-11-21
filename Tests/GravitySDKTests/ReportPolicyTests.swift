import Foundation
import XCTest
@testable import GravitySDK

final class ReportPolicyTests: XCTestCase {
    private func transport(_ code: URLError.Code, url: String = "https://h/v2/event") -> Error {
        NetworkError.transportError(code: code.rawValue, method: "POST", url: url)
    }

    func testNetworkCodesAreSkipped() {
        for code: URLError.Code in [.notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotFindHost,
            .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed, .internationalRoamingOff, .dataNotAllowed,
            .callIsActive, .cannotLoadFromNetwork] {
            XCTAssertEqual(ReportPolicy.verdict(for: URLError(code)), .skip, "\(code.rawValue)")
            XCTAssertEqual(ReportPolicy.verdict(for: transport(code)), .skip, "\(code.rawValue)")
            XCTAssertTrue(ReportPolicy.isNetwork(URLError(code)))
            XCTAssertFalse(ReportPolicy.isTLS(URLError(code)))
        }
        // A bridged NSError in NSURLErrorDomain is the same URLError.
        let bridged = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        XCTAssertEqual(ReportPolicy.verdict(for: bridged), .skip)
    }

    func testTlsCodesAreOneWarning() {
        for code: URLError.Code in [.serverCertificateUntrusted, .serverCertificateHasBadDate,
            .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected,
            .clientCertificateRequired] {
            XCTAssertEqual(ReportPolicy.verdict(for: URLError(code)), .tlsOnce, "\(code.rawValue)")
            XCTAssertEqual(ReportPolicy.verdict(for: transport(code)), .tlsOnce, "\(code.rawValue)")
            XCTAssertTrue(ReportPolicy.isTLS(URLError(code)))
            XCTAssertFalse(ReportPolicy.isNetwork(URLError(code)))
        }
        XCTAssertEqual(ReportPolicy.tlsPrefix, "Network.tls")
        XCTAssertEqual(ReportPolicy.tlsMessage, "TLS handshake failed")
    }

    func testOtherTransportCodesAreSent() {
        for code: URLError.Code in [.badURL, .unsupportedURL, .appTransportSecurityRequiresSecureConnection,
            .badServerResponse, .cannotParseResponse, .cannotDecodeContentData, .fileDoesNotExist,
            .cancelled, .userAuthenticationRequired] {
            XCTAssertEqual(ReportPolicy.verdict(for: URLError(code)), .send, "\(code.rawValue)")
            XCTAssertEqual(ReportPolicy.verdict(for: transport(code)), .send, "\(code.rawValue)")
            XCTAssertFalse(ReportPolicy.isNetwork(URLError(code)), "\(code.rawValue)")
        }
        XCTAssertEqual(ReportPolicy.verdict(for: nil), .send)
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.invalidURL("x")), .send)
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.invalidResponse), .send)
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.decodingError(NSError(domain: "d", code: 1))), .send)
        XCTAssertEqual(ReportPolicy.verdict(for: NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)), .send)
    }

    func test499IsSkipped() {
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.httpError(statusCode: 499, method: "POST", url: "https://h/v2/event")), .skip)
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.httpError(statusCode: 499, method: "GET", url: "https://h/v2/choose")), .skip)
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.httpError(statusCode: 500, method: "POST", url: "https://h/v2/event")), .send)
    }

    func test404OnChooseIsSkippedOnVisitSent() {
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.httpError(statusCode: 404, method: "POST", url: "https://h/v2/choose")), .skip)
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.httpError(statusCode: 404, method: "POST", url: "https://proxy.example/p/v2/choose?x=1")), .skip)
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.httpError(statusCode: 404, method: "POST", url: "https://h/v2/visit")), .send)
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.httpError(statusCode: 404, method: "GET", url: "https://h/v2/engagement?choose")), .send)
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.httpError(statusCode: 500, method: "POST", url: "https://h/v2/choose")), .send)
    }

    func testPosixSocketErrorsAreNetworkDirectlyAndAsUnderlyingError() {
        for code in [ECONNRESET, ENETDOWN, ENETUNREACH, ETIMEDOUT, ECONNREFUSED, EHOSTUNREACH] {
            let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            XCTAssertEqual(ReportPolicy.verdict(for: posix), .skip, "\(code)")
            XCTAssertTrue(ReportPolicy.isNetwork(posix))
            let wrapped = NSError(domain: "kNWErrorDomainPOSIX", code: 1, userInfo: [NSUnderlyingErrorKey: posix])
            XCTAssertEqual(ReportPolicy.verdict(for: wrapped), .skip, "\(code)")
            let unknownURL = NSError(domain: NSURLErrorDomain, code: NSURLErrorUnknown, userInfo: [NSUnderlyingErrorKey: wrapped])
            XCTAssertEqual(ReportPolicy.verdict(for: unknownURL), .skip, "\(code)")
        }
        XCTAssertEqual(ReportPolicy.verdict(for: POSIXError(.ECONNRESET)), .skip)
        // Other POSIX codes (disk, permissions) are reported.
        XCTAssertEqual(ReportPolicy.verdict(for: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))), .send)
        XCTAssertEqual(ReportPolicy.verdict(for: NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))), .send)
        // A known URL code decides even when an underlying socket error is attached.
        let badResponse = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET))])
        XCTAssertEqual(ReportPolicy.verdict(for: badResponse), .send)
        // An underlying certificate error is a TLS failure.
        let tls = NSError(domain: "wrapper", code: 1, userInfo: [NSUnderlyingErrorKey:
            NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)])
        XCTAssertEqual(ReportPolicy.verdict(for: tls), .tlsOnce)
        XCTAssertEqual(ReportPolicy.verdict(for: NSError(domain: "wrapper", code: 1)), .send)
    }

    func test404OnTrackingUrlEndingInChooseIsSent() {
        // Engagement and WRIMP URLs are GETs from the backend; only the repository's POST /choose is a miss.
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.httpError(statusCode: 404, method: "GET", url: "https://h/v2/choose")), .send)
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.httpError(statusCode: 404, method: "GET", url: "https://ev.example/track/choose?uid=1")), .send)
        XCTAssertEqual(ReportPolicy.verdict(for: NetworkError.httpError(statusCode: 404, method: "POST", url: "https://h/v2/choose")), .skip)
    }

    func testMoreReportableKeepsFirstFailureWithTheStrongestVerdict() {
        let server = NetworkError.httpError(statusCode: 503, method: "GET", url: "https://h/e")
        let network = URLError(.notConnectedToInternet)
        let tls = URLError(.serverCertificateUntrusted)
        // 503, then network failures: the 503 is what gets reported.
        var kept: Error? = nil
        for error in [server, network, network] as [Error] { kept = ReportPolicy.moreReportable(kept, error) }
        XCTAssertEqual(ReportPolicy.verdict(for: kept), .send)
        XCTAssertEqual((kept as? NetworkError)?.description, server.description)
        // Network first, then a server failure: the server failure still wins.
        kept = nil
        for error in [network, tls, server, NetworkError.httpError(statusCode: 500, method: "GET", url: "https://h/e")] as [Error] {
            kept = ReportPolicy.moreReportable(kept, error)
        }
        XCTAssertEqual((kept as? NetworkError)?.description, server.description)
        // Cancellation never hides a real failure.
        XCTAssertTrue(ReportPolicy.moreReportable(network, URLError(.cancelled)) is URLError)
        XCTAssertEqual((ReportPolicy.moreReportable(network, URLError(.cancelled)) as? URLError)?.code, .notConnectedToInternet)
        XCTAssertEqual((ReportPolicy.moreReportable(URLError(.cancelled), network) as? URLError)?.code, .notConnectedToInternet)
    }

    func testVisibleImpressionFailureNamesTheServerFailureBeforeNetworkRetries() async {
        let script = ScriptedFailures([
            NetworkError.httpError(statusCode: 503, method: "GET", url: "https://h/wrimp"),
            URLError(.notConnectedToInternet),
            URLError(.timedOut),
        ])
        let delivery = VisibleImpressionDelivery(send: { _ in throw script.next() },
                                                 retryable: EngagementTransport.isRetryable,
                                                 sleep: { _ in })
        let result = await delivery.deliverReportingFailure(urls: ["https://h/wrimp"])
        XCTAssertFalse(result.delivered)
        XCTAssertEqual((result.failure as? NetworkError)?.description, "GET https://h/wrimp -> 503")
    }

    func testVisibleImpressionNetworkOnlyFailureIsSkipped() async {
        let delivery = VisibleImpressionDelivery(send: { _ in throw URLError(.networkConnectionLost) },
                                                 retryable: EngagementTransport.isRetryable,
                                                 sleep: { _ in })
        let result = await delivery.deliverReportingFailure(urls: ["https://h/wrimp"])
        XCTAssertFalse(result.delivered)
        XCTAssertEqual(ReportPolicy.verdict(for: result.failure), .skip)
        let success = VisibleImpressionDelivery(send: { _ in }, sleep: { _ in })
        let delivered = await success.deliverReportingFailure(urls: ["https://h/ok"])
        XCTAssertTrue(delivered.delivered)
        XCTAssertNil(delivered.failure)
    }
}

private final class ScriptedFailures: @unchecked Sendable {
    private let lock = NSLock()
    private var errors: [Error]
    init(_ errors: [Error]) { self.errors = errors }
    func next() -> Error {
        lock.lock(); defer { lock.unlock() }
        return errors.count > 1 ? errors.removeFirst() : errors[0]
    }
}
