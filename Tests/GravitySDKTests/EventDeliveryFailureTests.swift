import Foundation
import XCTest
@testable import GravitySDK

private extension EventDeliveryResponse {
    static func status(_ status: Int, retryAfter: String? = nil) -> EventDeliveryResponse {
        EventDeliveryResponse(status: status, body: Data(), retryAfter: [retryAfter].compactMap { $0 })
    }
}

final class EventDeliveryFailureTests: XCTestCase {
    /// Wed, 18 Nov 2026 00:00:00 GMT.
    private let now = Date(timeIntervalSince1970: 1_794_960_000)

    private func classify(_ response: EventDeliveryResponse) -> EventFailure? {
        EventDeliveryClassifier.classify(response: response, error: nil, now: now)
    }

    private func classify(_ error: Error) -> EventFailure? {
        EventDeliveryClassifier.classify(response: nil, error: error, now: now)
    }

    private func parse(_ values: [String]) -> TimeInterval? {
        EventDeliveryClassifier.parseRetryAfter(values, now: now)
    }

    private func parse(_ value: String) -> TimeInterval? { parse([value]) }

    func testStatusTable() {
        func kind(_ s: Int, _ ra: String? = nil) -> EventFailureKind? { classify(.status(s, retryAfter: ra))?.kind }
        XCTAssertNil(kind(200)); XCTAssertNil(kind(204)); XCTAssertNil(kind(299))
        XCTAssertEqual(kind(499), .network)
        for s in [408, 429, 500, 502, 503, 599] { XCTAssertEqual(kind(s), .server, "\(s)") }
        XCTAssertEqual(kind(429, "120"), .retryAfter); XCTAssertEqual(kind(503, "120"), .retryAfter)
        XCTAssertEqual(kind(500, "120"), .server); XCTAssertEqual(kind(408, "120"), .server)
        for s in [300, 301, 302, 303, 304, 307, 308, 399, 401, 403, 404, 407] {
            XCTAssertEqual(kind(s), .configuration, "\(s)")
        }
        for s in [400, 402, 405, 409, 410, 413, 422, 451, 498] { XCTAssertEqual(kind(s), .rejected, "\(s)") }
        for s in [100, 102, 199, 600, 999, 0, -1] { XCTAssertEqual(kind(s), .local, "\(s)") }
    }

    func testStatusFailureCarriesStatusAndOnlyRetryAfterCarriesDelay() {
        XCTAssertEqual(classify(.status(429, retryAfter: "120")),
                       EventFailure(kind: .retryAfter, status: 429, retryAfter: 120, tls: false))
        XCTAssertEqual(classify(.status(503, retryAfter: "7200")),
                       EventFailure(kind: .retryAfter, status: 503, retryAfter: 3_600, tls: false))
        XCTAssertEqual(classify(.status(500, retryAfter: "120")),
                       EventFailure(kind: .server, status: 500, retryAfter: nil, tls: false))
        XCTAssertEqual(classify(.status(499)), EventFailure(kind: .network, status: 499, retryAfter: nil, tls: false))
        XCTAssertEqual(classify(.status(404)),
                       EventFailure(kind: .configuration, status: 404, retryAfter: nil, tls: false))
    }

    func testRetryAfterThatIsNotUsableIsServer() {
        for value in ["abc", "", "-5", "Tue, 17 Nov 2026 23:59:00 GMT", "Wed, 18 Nov 2026 00:00:00 GMT"] {
            XCTAssertEqual(classify(.status(429, retryAfter: value))?.kind, .server, value)
            XCTAssertEqual(classify(.status(503, retryAfter: value))?.kind, .server, value)
        }
    }

    func testErrorTable() {
        XCTAssertEqual(classify(URLError(.timedOut)), EventFailure(kind: .network, status: nil, retryAfter: nil, tls: false))
        XCTAssertEqual(classify(NetworkError.transportError(code: URLError.Code.notConnectedToInternet.rawValue,
                                                            method: "POST", url: "https://h/v2/event")),
                       EventFailure(kind: .network, status: nil, retryAfter: nil, tls: false))
        XCTAssertEqual(classify(NetworkError.transportError(code: -1202, method: "POST", url: "https://h/v2/event")),
                       EventFailure(kind: .network, status: nil, retryAfter: nil, tls: true))
        XCTAssertEqual(classify(URLError(.serverCertificateUntrusted))?.tls, true)
        XCTAssertEqual(classify(NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET)))?.kind, .network)

        XCTAssertEqual(classify(URLError(.httpTooManyRedirects)),
                       EventFailure(kind: .configuration, status: nil, retryAfter: nil, tls: false))
        XCTAssertEqual(classify(URLError(.redirectToNonExistentLocation))?.kind, .configuration)
        XCTAssertEqual(classify(NetworkError.transportError(code: URLError.Code.httpTooManyRedirects.rawValue,
                                                            method: "POST", url: "https://h/v2/event"))?.kind,
                       .configuration)

        XCTAssertEqual(classify(NetworkError.invalidResponse),
                       EventFailure(kind: .local, status: nil, retryAfter: nil, tls: false))
        XCTAssertEqual(classify(NSError(domain: "x", code: 1))?.kind, .local)
        XCTAssertEqual(classify(URLError(.badURL))?.kind, .local)
        XCTAssertEqual(classify(URLError(.appTransportSecurityRequiresSecureConnection))?.kind, .local)
    }

    /// An invalid proxy address must not look like a network or server failure: the queue
    /// keeps the entry under the local-failure budget instead of retrying it forever.
    func testInvalidEventAddressIsLocal() {
        for address in ["x", "", "ftp://h/v2/event", "https:///v2/event"] {
            XCTAssertEqual(classify(NetworkError.invalidURL(address)),
                           EventFailure(kind: .local, status: nil, retryAfter: nil, tls: false), address)
        }
    }

    func testErrorWinsOverResponseAndNothingIsLocal() {
        XCTAssertEqual(EventDeliveryClassifier.classify(response: .status(200), error: URLError(.timedOut), now: now)?.kind,
                       .network)
        XCTAssertEqual(EventDeliveryClassifier.classify(response: nil, error: nil, now: now)?.kind, .local)
    }

    func testParseRetryAfter() {
        XCTAssertEqual(EventDeliveryClassifier.minRetryAfter, 1)
        XCTAssertEqual(EventDeliveryClassifier.maxRetryAfter, 3_600)
        XCTAssertEqual(parse("120"), 120); XCTAssertEqual(parse(" 120 "), 120)
        XCTAssertEqual(parse("0"), 1); XCTAssertEqual(parse("1"), 1)
        XCTAssertEqual(parse("3600"), 3_600); XCTAssertEqual(parse("7200"), 3_600)
        XCTAssertEqual(parse("99999999999999999999"), 3_600)
        XCTAssertNil(parse("-5")); XCTAssertNil(parse("+5")); XCTAssertNil(parse("1.5")); XCTAssertNil(parse("12abc"))
        XCTAssertNil(parse("abc")); XCTAssertNil(parse("")); XCTAssertNil(parse("   ")); XCTAssertNil(parse([]))
        XCTAssertEqual(parse("Wed, 18 Nov 2026 00:00:30 GMT"), 30)
        XCTAssertEqual(parse("Thu, 19 Nov 2026 00:00:00 GMT"), 3_600)
        XCTAssertNil(parse("Tue, 17 Nov 2026 23:59:00 GMT"))
        XCTAssertNil(parse("Wed, 18 Nov 2026 00:00:00 GMT"))
        XCTAssertNil(parse("Wed, 99 Nov 2026 00:00:30 GMT"))
    }

    /// `HTTPURLResponse.value(forHTTPHeaderField:)` joins a repeated header with ", ", and an
    /// HTTP date has its own comma: the first usable value of the joined list wins.
    func testJoinedRetryAfterValues() {
        XCTAssertEqual(parse("120, 60"), 120)
        XCTAssertEqual(parse("abc, 60"), 60)
        XCTAssertEqual(parse("-5,60"), 60)
        XCTAssertEqual(parse("Wed, 18 Nov 2026 00:00:30 GMT, 60"), 30)
        XCTAssertEqual(parse("60, Wed, 18 Nov 2026 00:00:30 GMT"), 60)
        XCTAssertEqual(parse("Tue, 17 Nov 2026 23:59:00 GMT, 60"), 60)
        XCTAssertEqual(parse("Tue, 17 Nov 2026 23:59:00 GMT, Wed, 18 Nov 2026 00:00:45 GMT"), 45)
        XCTAssertEqual(parse("99999999999999999999, 60"), 3_600)
        XCTAssertNil(parse("abc, -5, Tue, 17 Nov 2026 23:59:00 GMT"))
        XCTAssertNil(parse(", ,"))
        // A stray day name does not swallow the next token.
        XCTAssertEqual(parse("Mon, 60"), 60)
        XCTAssertEqual(parse("Sun, 60, 30"), 60)
        XCTAssertEqual(parse("Wednesday, 18-Nov-26 00:00:30 GMT, 60"), 30)
        XCTAssertEqual(parse("Tuesday, 17-Nov-26 23:59:00 GMT, 60"), 60)
    }

    /// RFC 9110 obsolete date formats, accepted like Flutter's `HttpDate.parse` and Android.
    func testObsoleteHttpDateFormats() {
        XCTAssertEqual(parse("Wednesday, 18-Nov-26 00:00:30 GMT"), 30)
        XCTAssertNil(parse("Tuesday, 17-Nov-26 23:59:00 GMT"))
        XCTAssertEqual(parse("Wed Nov 18 00:00:30 2026"), 30)
        XCTAssertEqual(parse("Wed Nov 18 00:20:00 2026"), 1_200)
        XCTAssertEqual(parse("Sun Nov  1 00:00:00 2026"), nil)
        XCTAssertEqual(parse("Tue Dec  1 00:00:00 2026"), 3_600)
        XCTAssertNil(parse("Tue Nov 17 23:59:00 2026"))
        XCTAssertEqual(classify(.status(503, retryAfter: "Wed Nov 18 00:00:30 2026")),
                       EventFailure(kind: .retryAfter, status: 503, retryAfter: 30, tls: false))
    }

    /// Separate header values (as a test double or a future transport may pass them): the
    /// first usable one wins.
    func testSeveralRetryAfterValues() {
        XCTAssertEqual(parse(["abc", "60"]), 60)
        XCTAssertEqual(parse(["", "Wed, 18 Nov 2026 00:00:30 GMT", "60"]), 30)
        XCTAssertEqual(parse(["Tue, 17 Nov 2026 23:59:00 GMT", "60"]), 60)
        XCTAssertNil(parse(["abc", "-1"]))
    }

    func testRealResponseJoinsRepeatedHeaders() throws {
        let url = try XCTUnwrap(URL(string: "https://h/v2/event"))
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1",
                                                     headerFields: ["Retry-After": "abc, 90"]))
        let delivery = EventDeliveryResponse(response, body: Data())
        XCTAssertEqual(classify(delivery), EventFailure(kind: .retryAfter, status: 429, retryAfter: 90, tls: false))
    }
}
