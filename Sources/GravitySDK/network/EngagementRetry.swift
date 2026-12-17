import Foundation

/// Retry only ordinary engagement GETs. VisibleImpressionDelivery owns its own schedule.
internal struct EngagementRetry: Sendable {
    private let now: @Sendable () -> TimeInterval
    private let sleep: @Sendable (UInt64) async throws -> Void

    init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
        self.now = now
        self.sleep = sleep
    }

    func run(_ send: () async throws -> Void) async throws {
        let deadline = now() + 10
        let delays: [TimeInterval] = [1, 2, 4]
        var failure: Error?
        var repeatIndex = 0
        while true {
            try Task.checkCancellation()
            do {
                try await send()
                return
            } catch {
                guard !Task.isCancelled, !ReportPolicy.isCancellation(error) else { throw error }
                let retained = ReportPolicy.moreReportable(failure, error)
                failure = retained
                guard Self.isRetryable(error), repeatIndex < delays.count else { throw retained }
                let delay = delays[repeatIndex]
                guard now() + delay <= deadline else { throw retained }
                repeatIndex += 1
                try await sleep(UInt64(delay * 1_000_000_000))
                try Task.checkCancellation()
                guard now() <= deadline else { throw retained }
            }
        }
    }

    private static func isRetryable(_ error: Error) -> Bool {
        if case NetworkError.httpError(let status, _, _) = error {
            return status == 408 || status == 429 || (500...599).contains(status)
        }
        return ReportPolicy.isNetwork(error)
    }
}
