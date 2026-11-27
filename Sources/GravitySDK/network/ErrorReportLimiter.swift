import Foundation

/// How an admitted report's delivery to sdk-sentry ended.
internal enum ReportOutcome {
    /// sdk-sentry answered 2xx. The type stays taken for the launch.
    case delivered
    /// Transport failure, cancellation, 3xx, 408, 429 or 5xx: the same report may be sent again.
    case retryable
    /// Any other 4xx: sending it again would be refused again. The type stays taken.
    case final
}

/// Admits diagnostics before identity lookup, encoding or transport. A report type
/// (`fingerprint(for:)` of the sanitized message; the stack is not part of it) is admitted
/// at most once per process unless its delivery ends `.retryable`. At most `limit` attempts
/// per rolling minute and `limit` deliveries in flight; failed attempts spend the budget too.
/// At most `maxLaunchTypes` types are held per launch; once full, new types are not admitted.
internal final class ErrorReportLimiter {
    struct Permit {
        fileprivate let fingerprint: String
        fileprivate let id: UUID
    }

    private let lock = NSLock()
    private let now: () -> TimeInterval
    private let limit: Int
    private let maxLaunchTypes: Int
    private let window: TimeInterval = 60
    private var attempts: [TimeInterval] = []
    /// Types admitted in this process; a type leaves only on a `.retryable` outcome.
    private var launchTypes: Set<String> = []
    private var inFlight: [String: UUID] = [:]

    init(limit: Int = 10, maxLaunchTypes: Int = 1000,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.limit = max(0, limit)
        self.maxLaunchTypes = max(0, maxLaunchTypes)
        self.now = now
    }

    private static let uuid = pattern("[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}")
    /// Object addresses (`<Foo: 0x600003a1c2e0>`) and hex ids of eight or more characters with a digit.
    private static let hexId = pattern("\\b(?:0x[0-9a-fA-F]+|(?=[0-9a-fA-F]*[0-9])[0-9a-fA-F]{8,})\\b")
    /// `NetworkError.httpError` renders `POST https://h/v2/visit -> 503`; queue texts say `HTTP 503`.
    /// One pass, preserving an already classified status such as a redirect's `HTTP 3xx`.
    private static let statusOrDigits = pattern("-> ([1-5])(?:[0-9]{2}|xx)\\b|\\bHTTP ([1-5])(?:[0-9]{2}|xx)\\b|[0-9]+")

    private static func pattern(_ value: String) -> NSRegularExpression {
        // Constant patterns: a failure here is a programming error caught by the tests.
        try! NSRegularExpression(pattern: value)
    }

    /// The type of a report: `message` (already sanitized, with its `[prefix]`) with UUIDs and
    /// hex ids replaced by `<id>`, `-> 503` by its class `-> 5xx`, `HTTP 404` by `HTTP 4xx`
    /// and every other run of digits by `#`. All 5xx stay one type, while a lasting 4xx is
    /// not hidden behind an earlier 5xx.
    static func fingerprint(for message: String) -> String {
        var text = message
        for regex in [uuid, hexId] {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text),
                                                  withTemplate: "<id>")
        }
        let source = text as NSString
        var result = ""
        var cursor = 0
        for match in statusOrDigits.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            if match.range(at: 1).location != NSNotFound {
                result += "-> \(source.substring(with: match.range(at: 1)))xx"
            } else if match.range(at: 2).location != NSNotFound {
                result += "HTTP \(source.substring(with: match.range(at: 2)))xx"
            } else {
                result += "#"
            }
            cursor = match.range.location + match.range.length
        }
        return result + source.substring(from: cursor)
    }

    /// `stacktrace` is delivered with the report but never decides its type.
    func begin(message: String, stacktrace: String) -> Permit? {
        lock.lock()
        defer { lock.unlock() }
        let time = now()
        attempts.removeAll { time - $0 >= window }
        // Reject a spent budget before sanitizing; bound hung requests too.
        guard attempts.count < limit, inFlight.count < limit else { return nil }
        // Type exactly the sanitized, bounded message carried by a report.
        let fingerprint = Self.fingerprint(for: ReportSanitizer.sanitizeText(message, limit: 1000))
        guard !launchTypes.contains(fingerprint), launchTypes.count < maxLaunchTypes else { return nil }
        let permit = Permit(fingerprint: fingerprint, id: UUID())
        attempts.append(time)
        launchTypes.insert(fingerprint)
        inFlight[fingerprint] = permit.id
        return permit
    }

    func complete(_ permit: Permit, outcome: ReportOutcome) {
        lock.lock()
        defer { lock.unlock() }
        // A stale or double completion must not release or settle a newer retry of the same type.
        guard inFlight[permit.fingerprint] == permit.id else { return }
        inFlight.removeValue(forKey: permit.fingerprint)
        if outcome == .retryable { launchTypes.remove(permit.fingerprint) }
    }
}
