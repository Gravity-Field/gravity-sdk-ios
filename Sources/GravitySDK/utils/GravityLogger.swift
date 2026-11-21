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
        // Resolve the target at the call, not when the background send starts.
        let target = repository ?? GravityRepository.instance
        let stacktrace = error.map { NetworkError.diagnosticText($0) } ?? ""
        Task {
            await target.sendErrorMessage(message: "[\(prefix)] \(message)", stacktrace: stacktrace, level: level)
        }
    }
}
