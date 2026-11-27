import Foundation

/// How the queue treats a failed delivery of a queued `/event`.
internal enum EventFailureKind {
    /// The request did not reach the server, or the client gave up on it (HTTP 499). TLS
    /// failures land here too, with `EventFailure.tls`.
    case network
    /// The server saw the request but could not serve it: 408, 5xx, or 429/503 without a
    /// usable `Retry-After`.
    case server
    /// 429 or 503 with a usable `Retry-After`; wait `EventFailure.retryAfter`.
    case retryAfter
    /// The SDK is misconfigured for this server: 401, 403, 404, 407, a 3xx, or a redirect
    /// failure reported by `URLSession`.
    case configuration
    /// The server refused this request for good: any other 4xx.
    case rejected
    /// Something failed on the device: a non-network error (an invalid event address
    /// included) or an unexpected status (1xx, 600 and above).
    case local
}

/// A failed delivery, classified by `EventDeliveryClassifier`. `status` is set when the
/// server answered; `retryAfter` (seconds) only for `.retryAfter`, already clamped to
/// [`minRetryAfter`, `maxRetryAfter`]; `tls` only for a TLS `.network` failure, which the
/// caller reports as a warning.
internal struct EventFailure: Equatable {
    let kind: EventFailureKind
    let status: Int?
    let retryAfter: TimeInterval?
    let tls: Bool

    /// Infrastructure/backpressure responses retain the queue-wide server retry rule.
    var overload: Bool {
        kind == .server && status.map {
            [408, 429, 502, 503, 504, 520, 521, 522, 523, 524, 525, 526, 527, 530].contains($0)
        } == true
    }

    init(kind: EventFailureKind, status: Int? = nil, retryAfter: TimeInterval? = nil, tls: Bool = false) {
        self.kind = kind
        self.status = status
        self.retryAfter = retryAfter
        self.tls = tls
    }
}

/// Pure, stateless rules for the outcome of one `/event` delivery attempt.
internal enum EventDeliveryClassifier {
    /// Shortest pause a `Retry-After` header can ask for, in seconds.
    static let minRetryAfter: TimeInterval = 1
    /// Longest pause a `Retry-After` header can ask for, in seconds.
    static let maxRetryAfter: TimeInterval = 3_600

    /// Classifies one delivery attempt: the `response` that arrived, or the `error` thrown
    /// instead (an error wins when both are given). Returns nil for a 2xx response. `now` is
    /// the moment the response arrived, used to resolve a `Retry-After` HTTP date.
    ///
    /// The error branch reuses `ReportPolicy.isTLS` and `ReportPolicy.isNetwork`, so the queue
    /// and the error reporter agree on what a network failure is. `URLError.httpTooManyRedirects`
    /// and `.redirectToNonExistentLocation` (bare or as `NetworkError.transportError`) are
    /// configuration. Any other error is `.local`, including an invalid event address
    /// (`NetworkError.invalidURL`) and a non-HTTP response (`NetworkError.invalidResponse`).
    ///
    /// Callers handle queue control errors before classifying: cancellation
    /// (`ReportPolicy.isCancellation`), `EventNotSent` and a queue generation change are not
    /// delivery failures, and here they would count as `.local`.
    static func classify(response: EventDeliveryResponse?, error: Error?, now: Date) -> EventFailure? {
        if let error {
            if ReportPolicy.isTLS(error) { return EventFailure(kind: .network, tls: true) }
            if ReportPolicy.isNetwork(error) { return EventFailure(kind: .network) }
            if let code = ReportPolicy.transportCode(error), redirectCodes.contains(code) {
                return EventFailure(kind: .configuration)
            }
            return EventFailure(kind: .local)
        }
        guard let response else { return EventFailure(kind: .local) }
        let status = response.status
        if (200...299).contains(status) { return nil }
        if status == 499 { return EventFailure(kind: .network, status: status) }
        if status == 429 || status == 503, let delay = parseRetryAfter(response.retryAfter, now: now) {
            return EventFailure(kind: .retryAfter, status: status, retryAfter: delay)
        }
        let kind: EventFailureKind
        switch status {
        case 408, 429, 500...599: kind = .server
        case 401, 403, 404, 407, 300...399: kind = .configuration
        case 400...499: kind = .rejected
        default: kind = .local
        }
        return EventFailure(kind: kind, status: status)
    }

    private static let redirectCodes: Set<Int> = [
        URLError.Code.httpTooManyRedirects.rawValue, URLError.Code.redirectToNonExistentLocation.rawValue,
    ]

    /// Parses the `Retry-After` header `values` of one response; the first usable value wins.
    /// A value is delay-seconds (digits only) or an HTTP date in any of the three RFC 9110
    /// formats: IMF-fixdate (`Wed, 18 Nov 2026 00:00:30 GMT`), RFC 850
    /// (`Wednesday, 18-Nov-26 00:00:30 GMT`) or asctime (`Wed Nov 18 00:00:30 2026`, GMT).
    /// `HTTPURLResponse.value(forHTTPHeaderField:)` joins a repeated header with ", ", and an
    /// HTTP date has its own comma, so a value that is neither a whole number nor a whole date
    /// is read as a comma-separated list where a date spans two tokens.
    ///
    /// The pause is clamped to [`minRetryAfter`, `maxRetryAfter`]; a number too long for `Int`
    /// is the maximum. Returns nil when no value is usable: empty, not a number or date,
    /// negative, or a date that is not in the future (a stale date must not turn every
    /// response into a 1 s pause).
    static func parseRetryAfter(_ values: [String], now: Date) -> TimeInterval? {
        for raw in values {
            let value = raw.trimmingCharacters(in: .whitespaces)
            if let delay = seconds(value) ?? date(value, now: now) { return delay }
            let tokens = value.split(separator: ",", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard tokens.count > 1 else { continue }
            var index = 0
            while index < tokens.count {
                if let delay = seconds(tokens[index]) { return delay }
                if index + 1 < tokens.count, isDayName(tokens[index]),
                   let delay = date("\(tokens[index]), \(tokens[index + 1])", now: now) {
                    return delay
                }
                // One token at a time: after a stray day name ("Mon, 60") the next token is still
                // read on its own, and the second half of a stale date is neither seconds nor a day.
                index += 1
            }
        }
        return nil
    }

    private static func seconds(_ token: String) -> TimeInterval? {
        guard !token.isEmpty, token.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else {
            return nil
        }
        guard let seconds = Int(token) else { return maxRetryAfter }
        return clamp(TimeInterval(seconds))
    }

    private static func date(_ token: String, now: Date) -> TimeInterval? {
        let normalized = token.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        guard let date = httpDates.lazy.compactMap({ $0.date(from: normalized) }).first else { return nil }
        let delay = date.timeIntervalSince(now)
        return delay > 0 ? clamp(delay) : nil
    }

    private static func isDayName(_ token: String) -> Bool {
        dayNames.contains(token.lowercased())
    }

    private static func clamp(_ delay: TimeInterval) -> TimeInterval {
        min(max(delay, minRetryAfter), maxRetryAfter)
    }

    private static let dayNames: Set<String> = [
        "mon", "tue", "wed", "thu", "fri", "sat", "sun",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
    ]

    /// IMF-fixdate, RFC 850 and asctime (runs of spaces are collapsed before parsing, so a
    /// space-padded asctime day parses too). `DateFormatter` parsing is thread-safe on iOS 7+;
    /// the formatters are never mutated after creation.
    private static let httpDates: [DateFormatter] = [
        "EEE, dd MMM yyyy HH:mm:ss zzz",
        "EEEE, dd-MMM-yy HH:mm:ss zzz",
        "EEE MMM d HH:mm:ss yyyy",
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = format
        // RFC 9110: a two-digit RFC 850 year more than 50 years ahead is in the past.
        formatter.twoDigitStartDate = Calendar(identifier: .gregorian).date(byAdding: .year, value: -50, to: Date())
        return formatter
    }
}

/// A failure before the request went on the wire (the deferred event's body or session could
/// not be prepared): not an attempt; the queue waits like for the network (row 17).
internal struct EventNotSent: Error { let cause: Error }
