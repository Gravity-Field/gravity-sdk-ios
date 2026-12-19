import Foundation
#if canImport(Network)
import Network
#endif

/// Coalesces duplicate visibility callbacks for the same event URL and retries
/// transient delivery failures without re-sending URLs already acknowledged.
internal actor VisibleImpressionDelivery {
    private struct Flight {
        let id: UUID
        let task: Task<Outcome, Never>
    }

    /// `failure` is the failure worth reporting (`ReportPolicy.moreReportable`), nil on success.
    private struct Outcome {
        let success: Bool
        let failure: Error?
    }

    nonisolated let store: VisibleImpressionStore?
    private let discarded: (VisibleImpressionStore.Entry) -> Void
    private let acknowledged: (VisibleImpressionStore.Entry) -> Void
    private var drainFlight: (id: UUID, task: Task<Void, Never>)?
    private var stopped = false
    private var suspended: Bool
    private var permanentFailures: Set<String> = []
    private var retryTask: Task<Void, Never>?
    private var retryDelay: UInt64 = 30_000_000_000
    private var networkAvailable = false
    private let retrySleep: (UInt64) async throws -> Void
    #if canImport(Network)
    private var monitor: NWPathMonitor?
    #endif

    private let send: (String) async throws -> Void
    private let retryable: (Error) -> Bool
    private let sleep: (UInt64) async throws -> Void
    private var flights: [String: Flight] = [:]
    private var delivered: [String: TimeInterval] = [:]
    // Keep successful durable sends until their local removal succeeds (bounded by the queue TTL).
    private var durableDelivered: Set<String> = []

    init(send: @escaping (String) async throws -> Void,
         retryable: @escaping (Error) -> Bool = { _ in true },
         sleep: @escaping (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
         store: VisibleImpressionStore? = nil,
         retrySleep: @escaping (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
         startsSuspended: Bool = false,
         discarded: @escaping (VisibleImpressionStore.Entry) -> Void = { _ in },
         acknowledged: @escaping (VisibleImpressionStore.Entry) -> Void = { _ in }) {
        self.retrySleep = retrySleep
        self.suspended = startsSuspended
        self.store = store
        self.discarded = discarded
        self.acknowledged = acknowledged
        self.send = send
        self.retryable = retryable
        self.sleep = sleep
    }

    /// Owned by the SDK rather than the UI. Resume at initialization and every network restore.
    func start() async {
        guard !stopped else { return }
        suspended = false
        #if canImport(Network)
        if monitor == nil {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                Task { await self?.networkChanged(available: path.status == .satisfied) }
            }
            self.monitor = monitor
            monitor.start(queue: DispatchQueue(label: "GravitySDK.WRIMP.network"))
        }
        #endif
        await resumePending()
    }

    func stop() async {
        stopped = true
        retryTask?.cancel()
        retryTask = nil
        #if canImport(Network)
        monitor?.cancel()
        monitor = nil
        #endif
        // SDK reinitialization waits for the old sender before starting its successor.
        // Ordinary UI dismissal never calls stop and never cancels a delivery.
        if let flight = drainFlight { await flight.task.value }
    }

    func networkChanged(available: Bool) async {
        let restored = available && !networkAvailable
        networkAvailable = available
        if restored { await resumePending() }
    }

    /// External wakeups (insert/start/network restore) reset backoff; a timer does not.
    func resumePending(resetBackoff: Bool = true) async {
        guard store != nil, !stopped, !suspended else { return }
        if resetBackoff {
            retryDelay = 30_000_000_000
            retryTask?.cancel()
            retryTask = nil
        }
        if let flight = drainFlight { await flight.task.value; return }
        let id = UUID()
        let task = Task { await self.drainPending() }
        drainFlight = (id, task)
        await task.value
        if drainFlight?.id == id {
            drainFlight = nil
            scheduleRetry()
        }
    }

    private func drainPending() async {
        guard let store, !stopped else { return }
        retryTask?.cancel()
        retryTask = nil
        await store.waitForPendingWrites()
        guard !stopped else { return }
        try? store.prune()
        let liveKeys = Set(store.entries.flatMap { entry in entry.urls.map { entry.id.uuidString + $0 } })
        durableDelivered.formIntersection(liveKeys)
        permanentFailures.formIntersection(liveKeys)
        var attempted: Set<UUID> = []
        while let entry = store.entries.first(where: { !attempted.contains($0.id) }) {
            attempted.insert(entry.id)
            var attemptedURLs: Set<String> = []
            for url in entry.urls where attemptedURLs.insert(url).inserted {
                guard !stopped else { return }
                let key = entry.id.uuidString + url
                // Durable events are coalesced by opening ID, not a session-wide URL cache.
                // A fresh allowed opening may legitimately reuse an identical tracking URL.
                if await deliver(url: url, cacheKey: key) {
                    let current = store.entries.first(where: { $0.id == entry.id })
                    let isLast = current?.urls.allSatisfy({ $0 == url }) == true
                    let hasRejection = current?.hadRejection == true || current?.rejectedUrls?.isEmpty == false
                    if isLast && !hasRejection {
                        acknowledged(entry)
                    }
                    do {
                        try store.acknowledge(id: entry.id, url: url)
                        durableDelivered.remove(key)
                        if isLast && hasRejection { discarded(entry) }
                    }
                    catch { /* Keep the durable event and protection if the disk write fails. */ }
                } else if permanentFailures.contains(key) {
                    let remaining = store.entries.first(where: { $0.id == entry.id })?.urls ?? []
                    if remaining.allSatisfy({ permanentFailures.contains(entry.id.uuidString + $0) }) {
                        // Release protection after terminal rejection even when the disk is unwritable.
                        try? store.discard(id: entry.id)
                        permanentFailures = permanentFailures.filter { !$0.hasPrefix(entry.id.uuidString) }
                        discarded(entry)
                        break
                    }
                    do {
                        try store.reject(id: entry.id, url: url)
                        permanentFailures.remove(key)
                    } catch {
                        GravityLogger.e("VisibleImpression", "Unable to persist rejected tracking URL", error, sendToBack: false)
                    }
                }
            }
        }
    }

    private func scheduleRetry() {
        guard !stopped, let store, !store.entries.isEmpty else {
            retryDelay = 30_000_000_000
            return
        }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 900_000_000_000)
        retryTask = Task { [weak self, retrySleep] in
            do {
                try await retrySleep(delay)
                try Task.checkCancellation()
            } catch { return }
            await self?.resumePending(resetBackoff: false)
        }
    }

    func deliver(urls: [String]) async -> Bool {
        await deliverReportingFailure(urls: urls).delivered
    }

    /// Delivers every URL; `failure` is, of all attempts of a failed delivery, the first one
    /// worth a report, so "503, then network errors" names the 503. Nil if nothing failed
    /// before a cancellation.
    func deliverReportingFailure(urls: [String], scope: UUID? = nil) async -> (delivered: Bool, failure: Error?) {
        guard !urls.isEmpty else { return (false, nil) }
        var success = true
        var failure: Error?
        for url in Set(urls) {
            let result = await deliverOutcome(url: url, memoryScope: scope)
            success = success && result.success
            if let error = result.failure { failure = ReportPolicy.moreReportable(failure, error) }
        }
        return (success, success ? nil : failure)
    }

    private func deliver(url: String, cacheKey: String? = nil) async -> Bool {
        await deliverOutcome(url: url, cacheKey: cacheKey).success
    }

    private func deliverOutcome(url: String, cacheKey: String? = nil, memoryScope: UUID? = nil) async -> Outcome {
        let key = cacheKey ?? memoryScope.map { $0.uuidString + ":" + url } ?? url
        if cacheKey != nil, durableDelivered.contains(key) { return Outcome(success: true, failure: nil) }
        if cacheKey != nil, permanentFailures.contains(key) { return Outcome(success: false, failure: nil) }
        let time = ProcessInfo.processInfo.systemUptime
        delivered = delivered.filter { time - $0.value < 900 }
        if delivered[key] != nil { return Outcome(success: true, failure: nil) }
        if let flight = flights[key] { return await flight.task.value }

        let id = UUID()
        let task = Task { [send, retryable, sleep] () -> Outcome in
            var failure: Error?
            for attempt in 0..<3 {
                do {
                    try Task.checkCancellation()
                    try await send(url)
                    return Outcome(success: true, failure: nil)
                } catch is CancellationError {
                    return Outcome(success: false, failure: failure)
                } catch {
                    failure = ReportPolicy.moreReportable(failure, error)
                    guard retryable(error) else {
                        if cacheKey != nil { self.permanentFailures.insert(key) }
                        return Outcome(success: false, failure: failure)
                    }
                    guard attempt < 2 else { return Outcome(success: false, failure: failure) }
                    do { try await sleep(attempt == 0 ? 250_000_000 : 1_000_000_000) }
                    catch { return Outcome(success: false, failure: failure) }
                }
            }
            return Outcome(success: false, failure: failure)
        }
        flights[key] = Flight(id: id, task: task)
        let outcome = await task.value
        let success = outcome.success
        if flights[key]?.id == id { flights.removeValue(forKey: key) }
        if success {
            if cacheKey != nil { durableDelivered.insert(key) }
            delivered[key] = ProcessInfo.processInfo.systemUptime
            if delivered.count > 512, let oldest = delivered.min(by: { $0.value < $1.value })?.key {
                delivered.removeValue(forKey: oldest)
            }
        }
        return outcome
    }
}
