import Foundation

internal enum EventQueueDiagnostics {
    /// Reports go through the repository's limiter only (one type per launch, ten per minute).
    /// A `limiter` here is an extra gate for tests; production passes none, so one report
    /// never spends two budgets.
    @discardableResult
    static func report(_ message: String, limiter: ErrorReportLimiter? = nil,
                       send: @escaping @Sendable (String) async -> Void = {
                           await GravityRepository.instance.sendErrorMessage(message: $0, stacktrace: "")
                       }) -> Task<Void, Never>? {
        let safe = ReportSanitizer.sanitizeText(message, limit: 1000)
        GravityLogger.e("EventQueue", safe, sendToBack: false)
        guard let limiter else { return Task { await send(safe) } }
        guard let permit = limiter.begin(message: safe, stacktrace: "") else { return nil }
        return Task {
            await send(safe)
            limiter.complete(permit, outcome: .retryable)
        }
    }
}
