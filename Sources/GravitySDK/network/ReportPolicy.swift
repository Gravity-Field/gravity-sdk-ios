import Foundation

/// What `GravityLogger` does with a report caused by a given error.
internal enum ReportVerdict {
    /// Report as the caller described it.
    case send
    /// Do not report: a network failure, HTTP 499 or a campaign miss (404 on `/choose`).
    case skip
    /// Report one constant TLS warning instead; the per-launch type limit lets one through.
    case tlsOnce
}

/// Sentry rules 1–2: network failures (no network, timeout, dropped connection, DNS, refused
/// connection) and HTTP 499 are not SDK errors, a certificate failure is one warning per
/// launch, and 404 on `/choose` is a campaign miss. Everything else is reported, including a
/// bad or unsupported URL, cleartext refused by ATS, an unreadable response and file errors:
/// those are configuration or SDK faults.
///
/// The code comes from `URLError.code` or `NetworkError.transportError(code:…)`. Cancellation
/// is filtered by callers before a report is made; here it is neither network nor TLS.
internal enum ReportPolicy {
    static let tlsPrefix = "Network.tls"
    static let tlsMessage = "TLS handshake failed"

    /// `secureConnectionFailed` (-1200) is the generic handshake error a dropped connection
    /// produces, so it counts as network; certificate errors are `isTLS`.
    private static let networkCodes: Set<Int> = Set([
        URLError.Code.notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotFindHost,
        .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed, .internationalRoamingOff,
        .dataNotAllowed, .callIsActive, .cannotLoadFromNetwork,
    ].map(\.rawValue))

    /// -1201…-1206.
    private static let tlsCodes: Set<Int> = Set([
        URLError.Code.serverCertificateUntrusted, .serverCertificateHasBadDate,
        .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot,
        .clientCertificateRejected, .clientCertificateRequired,
    ].map(\.rawValue))

    /// Socket errors that reach the SDK as `NSPOSIXErrorDomain`, directly or as an underlying error.
    private static let networkPOSIXCodes: Set<Int> = Set([
        ECONNRESET, ENETDOWN, ENETUNREACH, ETIMEDOUT, ECONNREFUSED, EHOSTUNREACH,
    ].map(Int.init))

    private enum Kind { case network, tls, other }

    static func isNetwork(_ error: Error) -> Bool { kind(of: error) == .network }

    static func isTLS(_ error: Error) -> Bool { kind(of: error) == .tls }

    /// A known URL code decides; an unknown URL code (-1) or another domain defers to a POSIX
    /// code, then to `NSUnderlyingErrorKey` (a few levels deep).
    private static func kind(of error: Error, depth: Int = 0) -> Kind {
        if let code = transportCode(error), code != URLError.Code.unknown.rawValue {
            if networkCodes.contains(code) { return .network }
            return tlsCodes.contains(code) ? .tls : .other
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain { return networkPOSIXCodes.contains(nsError.code) ? .network : .other }
        if depth < 4, let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return kind(of: underlying, depth: depth + 1)
        }
        return .other
    }

    /// Task cancellation or a cancelled request: never a report, and never the cause kept.
    static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || transportCode(error) == URLError.Code.cancelled.rawValue
    }

    static func verdict(for error: Error?) -> ReportVerdict {
        guard let error else { return .send }
        if isTLS(error) { return .tlsOnce }
        if isNetwork(error) { return .skip }
        if case NetworkError.httpError(let status, let method, let url) = error {
            if status == 499 { return .skip }
            if status == 404 && isRepositoryChoose(method: method, url: url) { return .skip }
        }
        return .send
    }

    /// Of the failures of one call (retries, several URLs), the one to report: the first
    /// failure with the strongest verdict (`.send` over TLS over a skipped one, cancellation
    /// last). So "503, then network failures" still reports the 503.
    static func moreReportable(_ kept: Error?, _ next: Error) -> Error {
        guard let kept else { return next }
        return rank(next) > rank(kept) ? next : kept
    }

    private static func rank(_ error: Error) -> Int {
        if isCancellation(error) { return -1 }
        switch verdict(for: error) {
        case .send: return 2
        case .tlsOnce: return 1
        case .skip: return 0
        }
    }

    /// The URL error code of `URLError` or `NetworkError.transportError`, nil for anything else.
    static func transportCode(_ error: Error) -> Int? {
        if case NetworkError.transportError(let code, _, _) = error { return code }
        if let error = error as? URLError { return error.code.rawValue }
        return nil
    }

    /// The repository's `/choose` is a POST; tracking (engagement, WRIMP) URLs are GETs, so a
    /// tracking URL that happens to end in `/choose` still reports its 404.
    private static func isRepositoryChoose(method: String, url: String) -> Bool {
        guard method == "POST" else { return false }
        let path = URL(string: url)?.path
            ?? String(url.prefix { $0 != "?" && $0 != "#" })
        return path.hasSuffix("/choose")
    }
}
