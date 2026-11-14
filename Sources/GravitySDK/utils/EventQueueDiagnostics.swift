import Foundation

internal enum EventQueueDiagnostics {
    private static let sharedLimiter = ErrorReportLimiter()

    @discardableResult
    static func report(_ message: String, limiter: ErrorReportLimiter = sharedLimiter,
                       send: @escaping @Sendable (String) async -> Void = {
                           await GravityRepository.instance.sendErrorMessage(message: $0, stacktrace: "")
                       }) -> Task<Void, Never>? {
        let safe = ReportSanitizer.sanitizeText(message, limit: 1000)
        GravityLogger.e("EventQueue", safe, sendToBack: false)
        guard let permit = limiter.begin(message: safe, stacktrace: "") else { return nil }
        return Task {
            await send(safe)
            limiter.complete(permit, delivered: false)
        }
    }
}
