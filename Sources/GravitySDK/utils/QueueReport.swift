import Foundation

/// Why queue entries were dropped; the raw value is the text of the report message.
internal enum DropReason: String, Sendable {
    case expired
    case overflow
    case retryBudget = "retry budget"
    case rejected = "HTTP"
}

/// The queue storage step that failed.
internal enum StorageOperation: String, Sendable {
    case write
    case delete
}

/// A diagnostic of the `/event` queue. The queue does not report each failed delivery: drops
/// are summarized once per reason (per pass for sends), and every other report is one type per
/// launch under the repository's error-report limit. Reports carry no event data, response
/// bodies or error text: only statuses, counts and error type names.
internal enum QueueReport: Equatable, Sendable {
    /// `count` entries dropped for `reason`. `status` is the HTTP status of a `.rejected` drop;
    /// `errors` are the distinct failure descriptions behind the drop, at most five.
    case dropped(DropReason, count: Int, status: Int? = nil, errors: [String] = [])
    /// The server could not serve an event; `retryAfter` (seconds) when it asked to wait.
    case serverIncident(status: Int?, retryAfter: TimeInterval?)
    /// The server refused the SDK's configuration and the queue paused.
    case configurationPause(status: Int)
    /// The server refused the SDK's configuration for an event sent without the queue.
    case configurationRefused(status: Int)
    /// A send failed on the device; `type` is the error type name.
    case localFailure(type: String)
    /// The queue file could not be written or cleaned up; `type` is the error type name.
    case storageFailure(StorageOperation, type: String)
    /// Stored entries could not be read: `lost` damaged, `futureVersion` of a newer schema.
    case unreadable(lost: Int, futureVersion: Int)
    /// A 2xx answer to an event could not be read whole: `length` is its size in bytes and
    /// `error` the decoding error type (`DecodingError.<case>`); never the body itself.
    case unreadableResponse(length: Int, error: String)
    /// An event sent without the queue (queue off, body over the persistence limit) was
    /// rejected with `status`; `error` is the failure description. No queue entry was dropped.
    case rejectedOutsideQueue(status: Int?, error: String)
    /// An event body over the persistence limit went out without the queue.
    case bodyTooLarge
    /// A TLS failure: the same warning type as any other request's TLS failure.
    case tls

    static let prefix = "EventQueue"
    /// Distinct failure descriptions kept per drop summary.
    static let maxDescriptions = 5
    /// Longest failure description in a report.
    static let maxDescriptionLength = 200

    /// A sanitized description of at most `maxDescriptionLength` characters.
    static func boundedDescription(_ text: String) -> String {
        ReportSanitizer.sanitizeText(text, limit: maxDescriptionLength)
    }

    /// The report as sent: type prefix, message without the prefix, level and extra values.
    struct Diagnostic {
        let prefix: String
        let text: String
        let level: LogMessageLevel
        let extra: [String: String]
        var message: String { "[\(prefix)] \(text)" }
    }

    var diagnostic: Diagnostic {
        func queue(_ text: String, _ level: LogMessageLevel, _ extra: [String: String] = [:]) -> Diagnostic {
            Diagnostic(prefix: Self.prefix, text: text, level: level, extra: extra)
        }
        switch self {
        case .dropped(let reason, let count, let status, let errors):
            let described = errors.prefix(Self.maxDescriptions).map(Self.boundedDescription)
            var extra = ["count": String(count)]
            if let first = described.first {
                extra["error"] = first
                extra["errors"] = described.joined(separator: "; ")
            }
            let text = "Event queue dropped entries: " + reason.rawValue + (status.map { " \($0)" } ?? "")
            return queue(text, .warning, extra)
        case .serverIncident(let status, let retryAfter):
            let text = "Event delivery failed" + (status.map { ": HTTP \($0)" } ?? "")
                + (retryAfter == nil ? "" : " (Retry-After)")
            let extra = retryAfter.map { ["retryAfterMs": String(Int64(($0 * 1000).rounded()))] } ?? [:]
            return queue(text, .warning, extra)
        case .configurationPause(let status):
            return queue("Event queue paused: HTTP \(status)", .error)
        case .configurationRefused(let status):
            return queue("Event delivery refused by configuration: HTTP \(status)", .error)
        case .localFailure(let type):
            return queue("Event send failed locally: \(Self.boundedDescription(type))", .error)
        case .storageFailure(let operation, let type):
            return queue("Event queue storage unavailable: \(operation.rawValue) \(Self.boundedDescription(type))",
                         operation == .write ? .error : .warning)
        case .unreadable(let lost, let futureVersion):
            return queue("Event queue entries unreadable", .error, ["lost": String(lost), "futureVersion": String(futureVersion)])
        case .unreadableResponse(let length, let error):
            return queue("Event response unreadable", .warning,
                         ["length": String(length), "error": Self.boundedDescription(error)])
        case .rejectedOutsideQueue(let status, let error):
            return queue("Event rejected" + (status.map { ": HTTP \($0)" } ?? ""), .warning,
                         ["error": Self.boundedDescription(error)])
        case .bodyTooLarge:
            return queue("Event too large to persist", .warning)
        case .tls:
            // The type every other TLS failure reports under: one warning per launch in total.
            return Diagnostic(prefix: ReportPolicy.tlsPrefix, text: ReportPolicy.tlsMessage, level: .warning, extra: [:])
        }
    }
}

/// The drops of one pass (or one online send), grouped by reason and status in the order
/// they first appeared. Descriptions are deduplicated per group, at most five, each sanitized
/// and at most 200 characters.
internal struct DropSummary {
    private var keys: [Key] = []
    private var batches: [Key: Batch] = [:]

    private struct Key: Hashable { let reason: DropReason; let status: Int? }
    private struct Batch { var count = 0; var errors: [String] = [] }

    mutating func add(_ reason: DropReason, count: Int = 1, status: Int? = nil, error: String? = nil) {
        guard count > 0 else { return }
        let key = Key(reason: reason, status: status)
        if batches[key] == nil { keys.append(key); batches[key] = Batch() }
        batches[key]!.count += count
        if let error, batches[key]!.errors.count < QueueReport.maxDescriptions {
            let description = QueueReport.boundedDescription(error)
            if !batches[key]!.errors.contains(description) { batches[key]!.errors.append(description) }
        }
    }

    /// The summaries recorded so far, one per reason and status; empties the summary.
    mutating func take() -> [QueueReport] {
        let reports = keys.compactMap { key in
            batches[key].map { QueueReport.dropped(key.reason, count: $0.count, status: key.status, errors: $0.errors) }
        }
        keys = []
        batches = [:]
        return reports
    }
}

/// The description of a delivery failure: the error's type (a `NetworkError` case name without
/// its values) or `HTTP <status>`; never a response body or error text. Errors Foundation throws
/// arrive as bridged `NSError`s whose dynamic type is `NSError`, so they are named by domain:
/// `NSCocoaErrorDomain` → `CocoaError` (file errors), `NSURLErrorDomain` → `URLError`,
/// `NSPOSIXErrorDomain` → `POSIXError`. A Swift error keeps its own type name.
internal func failureDescription(response: EventDeliveryResponse?, error: Error?) -> String {
    if let error {
        if let network = error as? NetworkError {
            let name: String
            switch network {
            case .transportError: name = "transportError"
            case .invalidResponse: name = "invalidResponse"
            case .httpError: name = "httpError"
            case .decodingError: name = "decodingError"
            case .encodingError: name = "encodingError"
            case .invalidURL: name = "invalidURL"
            }
            return "NetworkError." + name
        }
        if error is DecodingError { return "DecodingError" }
        // Foundation throws bridged NSErrors: name them by domain, like the Swift error types.
        switch (error as NSError).domain {
        case NSCocoaErrorDomain: return "CocoaError"
        case NSURLErrorDomain: return "URLError"
        case NSPOSIXErrorDomain: return "POSIXError"
        default: return String(describing: type(of: error))
        }
    }
    if let response { return "HTTP \(response.status)" }
    return "unknown"
}

/// A process-wide "report once" flag. `configuration` is shared by the configuration pause
/// and the configuration refusal of an event sent without the queue; `unreadableResponse` by
/// the online and the queued `/event` answers. Clearing the queue does not reset them.
internal final class ReportOnceFlag: @unchecked Sendable {
    static let configuration = ReportOnceFlag()
    /// One unreadable 2xx `/event` answer report per launch, online and queued together.
    static let unreadableResponse = ReportOnceFlag()
    private let lock = NSLock()
    private var claimed = false

    /// True for the first caller only.
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }

    func resetForTests() {
        lock.lock(); defer { lock.unlock() }
        claimed = false
    }
}
