import Foundation
import os

internal class GravityLogger {

    internal static var logLevel: LogLevel = .error

    internal static func configure(_ logLevel: LogLevel) {
        self.logLevel = logLevel
    }

    internal static func d(prefix: String, _ message: String) {
        guard LogLevel.debug.rawValue >= logLevel.rawValue else { return }
        let logMessage = "[\(prefix)] \(message)"
        os_log(
            "[GravitySDK] %{public}@",
            log: .default,
            type: .default,
            logMessage
        )
        GravitySDK.instance.logListener?(.debug, logMessage)
    }

    internal static func i(prefix: String, _ message: String) {
        guard LogLevel.info.rawValue >= logLevel.rawValue else { return }
        let logMessage = "[\(prefix)] \(message)"
        os_log(
            "[GravitySDK] %{public}@",
            log: .default,
            type: .default,
            logMessage
        )
        GravitySDK.instance.logListener?(.info, logMessage)
    }

    /// Logs locally and, with `sendToBack`, reports to sdk-sentry (at most one delivered report
    /// per type per launch; an undelivered report is tried again). `error` is the failure being
    /// reported: `ReportPolicy` drops the report for a network failure, HTTP 499 or 404 on
    /// `/choose`, and turns a certificate failure into a TLS warning under the same delivery
    /// rule. Otherwise the report reads `[prefix] message: <diagnostic>`, so `message` says what
    /// failed without the error text.
    internal static func e(
        _ prefix: String,
        _ message: String,
        _ error: Error? = nil,
        sendToBack: Bool = true,
        repository: GravityRepository? = nil
    ) {
        log(prefix, message, error, level: .error, osLogType: .error, sendToBack: sendToBack, repository: repository)
    }

    /// Same as `e`, but the report carries `level: warning` and the local log is `.default`.
    internal static func w(
        _ prefix: String,
        _ message: String,
        _ error: Error? = nil,
        sendToBack: Bool = true,
        repository: GravityRepository? = nil
    ) {
        log(prefix, message, error, level: .warning, osLogType: .default, sendToBack: sendToBack, repository: repository)
    }

    private static func log(
        _ prefix: String,
        _ message: String,
        _ error: Error?,
        level: LogMessageLevel,
        osLogType: OSLogType,
        sendToBack: Bool,
        repository: GravityRepository?
    ) {
        if LogLevel.error.rawValue >= logLevel.rawValue {
            let logMessage: String
            if let error = error {
                logMessage = "[\(prefix)] \(message) - Error: \(NetworkError.diagnosticText(error))"
            } else {
                logMessage = "[\(prefix)] \(message)"
            }
            let safeLogMessage = ReportSanitizer.sanitizeText(logMessage, limit: 1000)
            os_log(
                "[GravitySDK] %{public}@",
                log: .default,
                type: osLogType,
                safeLogMessage
            )
            GravitySDK.instance.logListener?(.error, safeLogMessage)
        }

        guard sendToBack else { return }
        guard SdkConfiguration.shared.snapshot.errorReportingEnabled else { return }
        // Resolve the target at the call, not when the background send starts.
        let target = repository ?? GravityRepository.instance
        switch ReportPolicy.verdict(for: error) {
        case .skip:
            return
        case .tlsOnce:
            // One constant type, so the per-launch limit lets one warning through.
            Task {
                await target.sendErrorMessage(message: "[\(ReportPolicy.tlsPrefix)] \(ReportPolicy.tlsMessage)",
                                              stacktrace: "", level: .warning)
            }
        case .send:
            let reportMessage: String
            let stacktrace: String
            if let error {
                stacktrace = NetworkError.diagnosticText(error)
                reportMessage = "[\(prefix)] \(message): \(stacktrace)"
            } else {
                stacktrace = ""
                reportMessage = "[\(prefix)] \(message)"
            }
            Task {
                await target.sendErrorMessage(message: reportMessage, stacktrace: stacktrace, level: level)
            }
        }
    }
}
