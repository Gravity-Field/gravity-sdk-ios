import Foundation
import UIKit
import Network


private final class EventQueueEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    func read() -> UInt64 { lock.lock(); defer { lock.unlock() }; return value }
    func advance() { lock.lock(); defer { lock.unlock() }; value &+= 1 }
}

/// Wake-ups an observer has scheduled but the queue has not finished yet.
private final class PendingWakes: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func add(_ delta: Int) { lock.lock(); defer { lock.unlock() }; value += delta }
}

/// One serial disk owner and sender per API-key/section namespace. The online
/// reservation is durable even while it waits for another request's session.
internal actor OfflineEventQueue {
    /// Storage schema written into every entry as `v`.
    static let schema = 1
    /// 2026-01-01T00:00Z. A device without a clock battery starts near 1970 until it syncs: a wall
    /// time before this is no time to stamp, clamp or compare creation times with (N7, N8).
    static let minPlausibleWallClock = Date(timeIntervalSince1970: 1_767_225_600)

    /// A queued `/event` body. The address is not stored: it is a route read at
    /// send time, so a changed `proxyUrl` applies to entries already queued.
    struct Entry: Codable, Equatable, Sendable {
        var v: Int = OfflineEventQueue.schema
        let id: UUID
        var createdAt: Date
        var body: Data
        var attempts: Int = 0
        // Separate from backoff: only failed queued HTTP retries consume this
        // budget. Optional for queues written before the limit was introduced.
        var serverAttempts: Int? = nil
        var retryAt: Date? = nil
        var networkFailure = false
        var queuePause: Bool? = nil
        var identityLifetime: String? = nil
        var finalAnonymous: Bool? = nil
    }
    /// A stored entry whose body cannot be sent (not a JSON object): damaged, not a local
    /// failure. The queue skips it, removes it and counts it as lost (row 22).
    struct DamagedEntry: Error {}
    /// The storage is backing off after a failure; nothing was read.
    private struct StorageBackoff: Error {}
    struct Reservation: Sendable {
        let entry: Entry
        let generation: UInt64
        let persisted: Bool
    }
    /// `data` is the body of a 2xx answer.
    struct Delivery { let data: Data; let allowsResponse: Bool }

    private struct Flight {
        let task: Task<EventDeliveryResponse, Error>?
        let initial: Bool
        let persisted: Bool
    }
    /// Returns every HTTP answer; throws only for transport, cancellation and invalid address.
    typealias Sender = @Sendable (Entry) async throws -> EventDeliveryResponse

    nonisolated let fileURL: URL
    nonisolated let identityLifetime: EventIdentityLifetime
    private nonisolated let epoch = EventQueueEpoch()
    private nonisolated let pendingWakes = PendingWakes()
    private let send: Sender
    private let read: @Sendable (URL) throws -> Data
    private let write: @Sendable (Data, URL) throws -> Void
    private let clock: @Sendable () -> TimeInterval
    private let settings: @Sendable () -> OfflineQueueSettings
    private let now: @Sendable () -> Date
    private let jitter: @Sendable () -> Double
    private let retrySleep: @Sendable (UInt64) async throws -> Void
    private let log: @Sendable (String) -> Void
    private let report: @Sendable (QueueReport) -> Void
    /// Storage failures already reported, as (operation, error type), until the next successful write.
    private var reportedStorageFailures: Set<String> = []
    /// What the unsaved state does to the disk, nil once it is saved: a removal only (DELETE) or
    /// anything else (WRITE). A WRITE is never lowered back to a DELETE before it is saved.
    private var unsaved: StorageOperation?
    /// The removal of a delivered or rejected entry is not on disk yet. Passes stop until it is,
    /// so a restart can resend at most the entries delivered before the failure, as on Android.
    private var removalUnsaved = false
    /// Consecutive storage failures and, on `clock`, when the storage may be tried again.
    private var storageFailures = 0
    private var storageRetryAt: TimeInterval = 0
    /// Elements of a newer schema, kept as read and written back by every write but `clear()`.
    private var preserved: [Any] = []
    /// Lost entries are reported once per queue instance (row 22).
    private var unreadableReported = false
    private var namespacesSwept = false
    /// Expired and overflowing entries already removed in memory, reported once the disk has it.
    private var unreportedExpired = 0
    private var unreportedOverflow = 0
    private var entries: [Entry] = []
    private var loaded = false
    private var processLifetimes: [UUID: UUID] = [:]
    private var clearNeedsPersistence = false
    private var reserved: Set<UUID> = []
    private var ephemeral: Set<UUID> = []
    private var flights: [UUID: Flight] = [:]
    private var terminal: Set<UUID> = []
    private var cleanupAfter: Date?
    private var drain: (id: UUID, task: Task<Void, Never>)?
    private var queueBackoffLevel = 0
    private var retryTask: Task<Void, Never>?
    private var retryDeadline: Date?
    private var retryTimerId: UUID?
    private var suspended = true
    private var observers: [NSObjectProtocol] = []
    private let monitorFactory: @Sendable () -> NWPathMonitor?
    private var monitor: NWPathMonitor?
    private var networkAvailable = false

    init(fileURL: URL, settings: @escaping @Sendable () -> OfflineQueueSettings = { OfflineQueueSettings() },
         now: @escaping @Sendable () -> Date = { Date() },
         jitter: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
         retrySleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
         log: @escaping @Sendable (String) -> Void = { _ in },
         report: @escaping @Sendable (QueueReport) -> Void = { _ in },
         identityLifetime: EventIdentityLifetime? = nil,
         clock: @escaping @Sendable () -> TimeInterval = { MonotonicClock.now() },
         monitorFactory: @escaping @Sendable () -> NWPathMonitor? = { NWPathMonitor() },
         read: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) },
         write: @escaping @Sendable (Data, URL) throws -> Void = { data, url in try OfflineEventQueue.writeFile(data, url) }, send: @escaping Sender) {
        self.fileURL = fileURL
        self.read = read
        self.clock = clock
        self.identityLifetime = identityLifetime ?? EventIdentityLifetime(
            fileURL: fileURL.deletingLastPathComponent().appendingPathComponent("identity-lifetime.json"), log: log)
        self.write = write
        self.settings = settings
        self.now = now
        self.jitter = jitter
        self.retrySleep = retrySleep
        self.log = log
        self.report = report
        self.send = send
        self.monitorFactory = monitorFactory
    }

    nonisolated func generationToken() -> UInt64 { epoch.read() }

    func start() async {
        suspended = false
        if observers.isEmpty {
            observers = [
                NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification,
                    object: nil, queue: nil) { [weak self] _ in self?.scheduleRecoveryWake() },
                // Posted only by online /visit, /choose and /event answers (see `makeRequest`).
                NotificationCenter.default.addObserver(forName: .gravitySDKRequestSucceeded,
                    object: nil, queue: nil) { [weak self] _ in self?.scheduleRecoveryWake() }
            ]
            if let monitor = monitorFactory() {
                monitor.pathUpdateHandler = { [weak self] path in
                    Task { await self?.networkChanged(path.status == .satisfied) }
                }
                self.monitor = monitor
                monitor.start(queue: DispatchQueue(label: "GravitySDK.event-queue.network"))
            }
        }
        await wake()
    }

    /// Counted synchronously, so a test that posts and then waits for `isIdleForTests`
    /// cannot miss a wake-up that has not reached the actor yet.
    private nonisolated func scheduleRecoveryWake() {
        let pending = pendingWakes
        pending.add(1)
        Task { [weak self] in
            await self?.wake(networkRecovered: true)
            pending.add(-1)
        }
    }

    /// Tests: no scheduled wake-up, drain or send is still running (a pending timer is allowed).
    func isIdleForTests() -> Bool { pendingWakes.count == 0 && drain == nil && flights.isEmpty }

    func stop() async {
        suspended = true
        retryTask?.cancel()
        retryTask = nil
        retryTimerId = nil
        retryDeadline = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        monitor?.cancel()
        monitor = nil
        drain?.task.cancel()
        for flight in flights.values where !flight.initial { flight.task?.cancel() }
        if let drain { await drain.task.value }
    }

    private func networkChanged(_ available: Bool) async {
        let restored = available && !networkAvailable
        networkAvailable = available
        if restored { await wake(networkRecovered: true) }
    }

    func settingsChanged() async {
        retryTask?.cancel()
        retryTask = nil
        retryTimerId = nil
        retryDeadline = nil
        if !suspended { await runDrain(force: true, networkRecovered: false) }
    }

    func pendingCount() -> Int {
        do { if settings().enabled { try prepare(force: true) } else { try load(force: true) }; return entries.filter { !terminal.contains($0.id) }.count }
        catch { log("Unable to read or prune the event queue"); return 0 }
    }

    func reserve(body: Data, generation: UInt64, identity: EventIdentityLifetime.Snapshot? = nil) -> Reservation? {
        guard !Task.isCancelled, generation == generationToken() else { return nil }
        var entry = Entry(id: UUID(), createdAt: now(), body: body)
        let lifetime = identity ?? identityLifetime.snapshot()
        entry.identityLifetime = lifetime.token
        var persisted = settings().enabled
        if persisted {
            guard Self.validBody(body) else { return nil }
            do {
                // One overflow summary for this reserve: the prune's and the new entry's.
                let pruned = try prepare(deferOverflow: true)
                let all = entries + [entry]
                let next = Array(all.suffix(settings().maxEntries))
                do { try persist(next) }
                catch { unreportedOverflow += pruned; throw error }
                let overflow = pruned + all.count - next.count
                if overflow > 0 { report(.dropped(.overflow, count: overflow)) }
            } catch {
                // The failed read or write has been reported where it happened.
                log("Event reserve write failed; sending online without persistence")
                persisted = false
            }
        }
        processLifetimes[entry.id] = lifetime.processToken
        reserved.insert(entry.id)
        if !persisted { ephemeral.insert(entry.id) }
        return Reservation(entry: entry, generation: generation, persisted: persisted)
    }

    func sendReserved(_ reservation: Reservation, body: Data, identity: EventIdentityLifetime.Snapshot? = nil, sender: Sender? = nil) async -> Delivery? {
        // An online send has no pass: its drop goes out when the send ends, however it ends.
        var drops = DropSummary()
        defer { drops.take().forEach(report) }
        let id = reservation.entry.id
        ephemeral.remove(id)
        guard reserved.contains(id), reservation.generation == generationToken(), !Task.isCancelled else {
            scheduleRetry(); return nil
        }
        var entry = reservation.entry
        let liveIdentity = identity ?? identityLifetime.snapshot()
        do {
            if reservation.persisted {
                guard let value = try resolveBody(id: id, body: body, generation: reservation.generation, liveIdentity: liveIdentity) else { return nil }
                entry = value
            } else { entry = try resolvedLive(entry, proposedBody: body, identity: liveIdentity) }
            if reservation.persisted && !entries.contains(where: { $0.id == id }) { return nil }
        } catch { log("Event identity could not be persisted before send"); scheduleRetry(); return nil }
        reserved.remove(id)
        let response = await attempt(entry, generation: reservation.generation, persisted: reservation.persisted,
            initial: true, sender: sender ?? send, drops: &drops)
        scheduleRetry()
        guard let response else { return nil }
        // The live SessionManager lease owns response adoption, as on main.
        return Delivery(data: response, allowsResponse: true)
    }

    func release(_ reservation: Reservation) {
        reserved.remove(reservation.entry.id)
        ephemeral.remove(reservation.entry.id)
        scheduleRetry()
    }

    func submit(body: Data, generation: UInt64) async -> Data? {
        guard let reservation = reserve(body: body, generation: generation) else { return nil }
        return await sendReserved(reservation, body: body)?.data
    }

    /// Binding and its disk write share the lifetime lock with reset/restore.
    func resolveBody(id: UUID, body: Data, generation: UInt64, liveIdentity: EventIdentityLifetime.Snapshot? = nil) throws -> Entry? {
        guard generation == generationToken() else { return nil }
        try prepare()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return nil }
        // Linearize the owner decision under the short memory lock. A known
        // owner chosen before a boundary stays frozen; disk work never owns it.
        let value: Entry
        if let liveIdentity {
            value = try resolvedLive(entries[index], proposedBody: body, identity: liveIdentity)
            processLifetimes[id] = liveIdentity.processToken
        } else {
            value = try identityLifetime.scoped { try resolved(entries[index], proposedBody: body) }
        }
        if value != entries[index] {
            var next = entries
            next[index] = value
            try persist(next)
        }
        return value
    }

    func allowsBinding(_ entry: Entry) -> Bool {
        entry.finalAnonymous != true && identityLifetime.matches(entry.identityLifetime,
            process: processLifetimes[entry.id] ?? identityLifetime.initialProcessToken)
    }

    /// A UID-less live request follows main's current session after waiting.
    /// Freeze that selected owner before sending; lifetime fences apply to replay.
    private func resolvedLive(_ original: Entry, proposedBody: Data, identity: EventIdentityLifetime.Snapshot) throws -> Entry {
        if Self.hasIdentity(original.body) { return try resolved(original, proposedBody: proposedBody) }
        var value = original
        value.body = proposedBody
        value.identityLifetime = identity.token
        value.finalAnonymous = nil
        return value
    }

    private func resolved(_ original: Entry, proposedBody: Data) throws -> Entry {
        if Self.hasIdentity(original.body) {
            var value = original
            var object = try JSONSerialization.jsonObject(with: original.body) as? [String: Any] ?? [:]
            let proposed = try JSONSerialization.jsonObject(with: proposedBody) as? [String: Any] ?? [:]
            var owner = object["user"] as? [String: Any] ?? [:]
            let nextOwner = proposed["user"] as? [String: Any] ?? [:]
            // Freeze a known UID and session; fill only a session not known at enqueue time.
            if owner["ses"] as? String == nil,
                let uid = owner["uid"] as? String, uid == nextOwner["uid"] as? String,
                let session = nextOwner["ses"] as? String, owner["ses"] as? String != session {
                owner["ses"] = session
                object["user"] = owner
                value.body = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            }
            return value
        }
        var value = original
        if original.finalAnonymous == true || identityLifetime.hasDurablyEnded(original.identityLifetime) {
            var object = try JSONSerialization.jsonObject(with: original.body) as? [String: Any] ?? [:]
            let user = object["user"] as? [String: Any] ?? [:]
            if !user.isEmpty {
                object["user"] = [String: String]()
                value.body = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
            }
            value.finalAnonymous = true
        } else if allowsBinding(original) {
            let proposed = try JSONSerialization.jsonObject(with: proposedBody) as? [String: Any]
            let proposedUser = proposed?["user"] as? [String: Any]
            // Deferred anonymous events may bind the device UID, never a host custom identity.
            if proposedUser?["custom"] == nil { value.body = proposedBody }
        }
        // A process-only barrier leaves the durable token unchanged.
        // Do not persist finalAnonymous without a durable identity boundary.
        return value
    }

    private static func hasIdentity(_ body: Data) -> Bool {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let user = object?["user"] as? [String: Any]
        return user?["uid"] is String || user?["custom"] is String
    }

    func clear() throws {
        epoch.advance()
        retryTask?.cancel()
        retryTask = nil
        retryTimerId = nil
        retryDeadline = nil
        drain?.task.cancel()
        flights.values.forEach { $0.task?.cancel() }
        reserved = []
        ephemeral = []
        terminal = []
        entries = []
        queueBackoffLevel = 0
        processLifetimes = [:]
        preserved = []
        unreportedExpired = 0
        unreportedOverflow = 0
        loaded = true
        clearNeedsPersistence = true
        // The host gets the failure as a thrown error; it is not reported.
        do { try persist([], operation: nil); clearNeedsPersistence = false }
        catch { log("Event queue clear could not be persisted"); throw OfflineQueueError.storageUnavailable }
    }

    func flush() async { await runDrain(force: true, networkRecovered: false) }

    private func wake(networkRecovered: Bool = false) async {
        guard !suspended else { return }
        await runDrain(force: false, networkRecovered: networkRecovered)
    }

    private func runDrain(force: Bool, networkRecovered: Bool) async {
        guard settings().enabled, force || !suspended else { return }
        if let current = drain {
            await current.task.value
            // A joined drain may have made its final scan before this wake's
            // entries became eligible. Recheck instead of losing that wake.
            if drain?.id == current.id { drain = nil }
            await runDrain(force: force, networkRecovered: networkRecovered)
            return
        }
        do { try prepare(force: force) }
        catch { storageUnavailable(); scheduleRetry(); return }
        if !force, activeQueuePause(networkRecovered: networkRecovered) != nil {
            scheduleRetry()
            return
        }
        if force || (networkRecovered && !entries.contains(where: { $0.queuePause == true && !$0.networkFailure })) {
            queueBackoffLevel = 0
        }
        retryTask?.cancel()
        retryTask = nil
        retryTimerId = nil
        retryDeadline = nil
        let id = UUID()
        let task = Task { await self.drainEntries(force: force, networkRecovered: networkRecovered) }
        drain = (id, task)
        await task.value
        if drain?.id == id { drain = nil; scheduleRetry() }
    }

    /// One pass. The drops of its sends go out as one summary per reason and status when the
    /// pass ends, however it ends (done, stopped, cleared or cancelled).
    private func drainEntries(force: Bool, networkRecovered: Bool) async {
        var drops = DropSummary()
        defer { drops.take().forEach(report) }
        var attempted: Set<UUID> = []
        while !Task.isCancelled && settings().enabled {
            do { try prepare(force: force) }
            catch { storageUnavailable(); return }
            // Only rewrites (restamp, retry time, attempts) may stay unsaved while sending.
            if removalUnsaved { return }
            guard let entry = entries.first(where: {
                !attempted.contains($0.id) && !reserved.contains($0.id) && flights[$0.id] == nil && !terminal.contains($0.id)
                    && (force || ($0.retryAt ?? .distantPast) <= now() || (networkRecovered && $0.networkFailure))
            }) else { return }
            attempted.insert(entry.id)
            _ = await attempt(entry, generation: generationToken(), persisted: true, initial: false, sender: send, drops: &drops)
            // A permanent rejection is removed and never blocks the next event.
            // A transient failure stops the drain to avoid hammering an offline host.
            if entries.contains(where: { $0.id == entry.id }) { return }
        }
    }

    private func attempt(_ entry: Entry, generation: UInt64, persisted: Bool, initial: Bool, sender: @escaping Sender,
                         drops: inout DropSummary) async -> Data? {
        guard generation == generationToken(), !Task.isCancelled, flights[entry.id] == nil,
              !persisted || entries.contains(where: { $0.id == entry.id }) else { return nil }
        let result: Result<EventDeliveryResponse, Error>
        if initial {
            // Keep the live send in its caller's task: cancellation from the
            // HTTP log listener must still cancel that caller. Clear invalidates
            // its result; an online request already on the wire cannot be recalled.
            flights[entry.id] = Flight(task: nil, initial: true, persisted: persisted)
            do { result = .success(try await sender(entry)) }
            catch { result = .failure(error) }
        } else {
            let task = Task<EventDeliveryResponse, Error> {
                try Task.checkCancellation()
                guard generation == self.generationToken(), self.entries.contains(where: { $0.id == entry.id }) else {
                    throw CancellationError()
                }
                return try await sender(entry)
            }
            flights[entry.id] = Flight(task: task, initial: false, persisted: persisted)
            result = await withTaskCancellationHandler(operation: { await task.result }, onCancel: { task.cancel() })
        }
        flights.removeValue(forKey: entry.id)
        guard generation == generationToken(), !persisted || entries.contains(where: { $0.id == entry.id }) else { return nil }
        if persisted, case .failure(let error) = result, error is DamagedEntry {
            // Not a delivery failure: the stored body cannot be sent. Skip it for good.
            forget(entry.id)
            entriesLost(1)
            return nil
        }
        let response: EventDeliveryResponse?
        let failureError: Error?
        switch result {
        case .success(let value): response = value; failureError = nil
        case .failure(let error): response = nil; failureError = error
        }
        if let response, response.isSuccess {
            if !initial { queueBackoffLevel = 0 }
            if persisted { forget(entry.id) }
            return response.body
        }
        // Retry decisions still take the previous `NetworkError.httpError` path until the queue
        // applies its own classification; reports already follow the classifier. A failed
        // attempt alone is never reported: network failures are silent, TLS is one shared
        // warning, a local failure is reported by type, drops go into the summary.
        let legacy = failureError ?? NetworkError.httpError(statusCode: response?.status ?? 0, method: "POST")
        let failure = ReportPolicy.isCancellation(legacy) ? nil
            : EventDeliveryClassifier.classify(response: response, error: failureError, now: now())
        let description = failureDescription(response: response, error: failureError)
        if let failure {
            if !persisted { reportUnqueued(failure, description: description, drops: &drops) }
            else if failure.tls { report(.tls) }
            else if failure.kind == .local { report(.localFailure(type: description)) }
        }
        guard persisted else { return nil }
        if Self.retryable(legacy) {
            if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                var next = entries
                if !initial, Self.isServerFailure(legacy) {
                    let failures = min(max(0, next[index].serverAttempts ?? 0), 5) + 1
                    if failures >= 5 {
                        log("Event dropped after five queued server failures")
                        drops.add(.retryBudget, error: description)
                        forget(entry.id)
                        return nil
                    }
                    next[index].serverAttempts = failures
                }
                let attempts = min(max(0, next[index].attempts), 30)
                next[index].attempts = attempts + 1
                let schedule: [Double] = [5, 15, 45, 120, 300, 900]
                let random = jitter()
                let factor = 0.8 + 0.4 * (random.isFinite ? min(max(0, random), 1) : 0.5)
                let level = initial ? attempts : queueBackoffLevel
                next[index].retryAt = now().addingTimeInterval(schedule[min(level, schedule.count - 1)] * factor)
                next[index].networkFailure = !Self.isServerFailure(legacy)
                next[index].queuePause = true
                if !initial { queueBackoffLevel = min(queueBackoffLevel + 1, 30) }
                else { queueBackoffLevel = max(queueBackoffLevel, min(attempts + 1, 30)) }
                // A refused backoff write cannot authorize a fresh identity or
                // remove the already durable original event.
                do { try persist(next, keepOnFailure: true) }
                catch { log("Event retry timing could not be persisted") }
            }
        } else {
            // A local failure (an invalid address) was reported above; an HTTP refusal is a drop.
            if failure?.kind != .local, let status = response?.status {
                drops.add(.rejected, status: status, error: description)
            }
            forget(entry.id)
        }
        return nil
    }

    /// An online send that is not in the queue (queue off, write refused): reported by the
    /// general rules, without a pause or an attempt count.
    private func reportUnqueued(_ failure: EventFailure, description: String, drops: inout DropSummary) {
        switch failure.kind {
        case .network:
            if failure.tls { report(.tls) }
        case .server, .retryAfter:
            report(.serverIncident(status: failure.status, retryAfter: failure.retryAfter))
        case .configuration:
            if ReportOnceFlag.configuration.claim() { report(.configurationRefused(status: failure.status ?? 0)) }
        case .rejected:
            drops.add(.rejected, status: failure.status, error: description)
        case .local:
            report(.localFailure(type: description))
        }
    }

    private func forget(_ id: UUID) {
        terminal.insert(id)
        do { try persist(entries.filter { $0.id != id }, operation: .delete, keepOnFailure: true); terminal.remove(id) }
        catch {
            // Do not resend an acknowledged/permanently rejected event in this process just
            // because its local deletion failed. It leaves memory now, so any later successful
            // write (another flight's retry time, a reserve) also removes it from disk.
            removalUnsaved = true
            cleanupAfter = now().addingTimeInterval(5)
            log("Delivered or rejected event could not be removed from storage")
        }
    }

    private func activeQueuePause(networkRecovered: Bool = false) -> Date? {
        entries.first { entry in
            entry.queuePause == true && !terminal.contains(entry.id)
                && (entry.retryAt ?? .distantPast) > now()
                && !(networkRecovered && entry.networkFailure)
        }?.retryAt
    }

    private func scheduleRetry() {
        guard !suspended, settings().enabled else { return }
        let eligible = entries.filter { !reserved.contains($0.id) && flights[$0.id] == nil }
        let fallback = now().addingTimeInterval(5)
        var candidates: [Date] = []
        if !eligible.isEmpty || cleanupAfter != nil {
            candidates.append(activeQueuePause() ?? eligible.map { terminal.contains($0.id) ? (cleanupAfter ?? fallback) : ($0.retryAt ?? fallback) }.min()
                ?? cleanupAfter ?? fallback)
        }
        // An unread file or unsaved state is tried again when the storage backoff ends.
        if storageFailures > 0, !loaded || unsaved != nil {
            candidates.append(now().addingTimeInterval(max(0, storageRetryAt - clock())))
        }
        guard let earliest = candidates.min() else { return }
        if retryTask != nil, let retryDeadline, retryDeadline <= earliest { return }
        retryTask?.cancel()
        retryDeadline = earliest
        let timerId = UUID()
        retryTimerId = timerId
        let delay = max(0, min(1080, earliest.timeIntervalSince(now())))
        let nanos = UInt64(delay * 1_000_000_000)
        retryTask = Task { [weak self, retrySleep] in
            do { try await retrySleep(nanos); try Task.checkCancellation() }
            catch { return }
            await self?.timerFired(timerId)
        }
    }

    private func timerFired(_ id: UUID) async {
        guard retryTimerId == id else { return }
        retryTask = nil
        retryDeadline = nil
        retryTimerId = nil
        await wake()
    }

    /// Reads the file once. A damaged element or file is skipped and counted as lost, an element
    /// of a newer schema is kept aside (`preserved`), and the losses are reported once per queue
    /// instance and dropped from disk by the next write. A read failure (not a missing file)
    /// propagates without touching the file; the next read waits for the storage backoff unless
    /// `force` (a host call).
    private func load(force: Bool = false) throws {
        if clearNeedsPersistence { try persist([], operation: .delete); clearNeedsPersistence = false }
        guard !loaded else { return }
        if !force, storageBackingOff { throw StorageBackoff() }
        sweepOldNamespaces()
        let data: Data
        do { data = try read(fileURL) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            entries = []
            preserved = []
            loaded = true
            return
        } catch {
            // The queue cannot be used: reported as a write failure, as nothing is unsaved.
            storageFailed(.write, error)
            throw error
        }
        let stored = Self.decode(data)
        entries = stored.entries
        preserved = stored.preserved
        loaded = true
        if stored.lost > 0 {
            markUnsaved(.write)
            entriesLost(stored.lost)
        }
        // The storage works again and nothing waits to be written.
        if unsaved == nil { storageSaved() }
    }

    /// Decodes element by element. A file that is not a JSON array is one lost entry.
    private static func decode(_ data: Data) -> (entries: [Entry], preserved: [Any], lost: Int) {
        guard let array = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return ([], [], 1) }
        let decoder = JSONDecoder()
        var entries: [Entry] = []
        var preserved: [Any] = []
        var lost = 0
        for element in array {
            let object = element as? [String: Any]
            if let version = object?["v"] as? Int, version > schema { preserved.append(element); continue }
            guard let object, let bytes = try? JSONSerialization.data(withJSONObject: object),
                  let entry = try? decoder.decode(Entry.self, from: bytes),
                  validBody(entry.body), entry.createdAt.timeIntervalSince1970.isFinite else { lost += 1; continue }
            entries.append(entry)
        }
        return (entries, preserved, lost)
    }

    /// Lost entries go out as one `.unreadable` per queue instance, with their count.
    private func entriesLost(_ count: Int) {
        guard count > 0 else { return }
        guard !unreadableReported else { log("Damaged event queue entries were skipped"); return }
        unreadableReported = true
        report(.unreadable(lost: count, futureVersion: preserved.count))
    }

    /// I6: queue files of other API-key/section namespaces cannot be sent by this queue. Once,
    /// at the first load, those older than the delivery TTL are deleted; this file and the files
    /// of queues open in this process stay. Deletion failures are ignored.
    private func sweepOldNamespaces() {
        guard !namespacesSwept else { return }
        namespacesSwept = true
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? manager.contentsOfDirectory(at: fileURL.deletingLastPathComponent(),
                                                          includingPropertiesForKeys: keys) else { return }
        let kept = Set(([fileURL] + EventQueueRegistry.liveFileURLs()).map { $0.resolvingSymlinksInPath().path })
        let time = now()
        let maxAge = settings().maxAge
        for url in urls where Self.isNamespaceFile(url.lastPathComponent) && !kept.contains(url.resolvingSymlinksInPath().path) {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  let modified = values.contentModificationDate, time.timeIntervalSince(modified) > maxAge else { continue }
            try? manager.removeItem(at: url)
        }
    }

    /// `^[0-9a-f]{64}\.json$`: SHA-256 of API key and section.
    private static func isNamespaceFile(_ name: String) -> Bool {
        guard name.hasSuffix(".json") else { return false }
        let hash = name.dropLast(5)
        return hash.count == 64 && hash.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// Restamps, rebinds and drops expired and overflowing entries. Once the wall clock is
    /// plausible, a creation time in the future (row 23) or from before the clock was set (N8)
    /// becomes now, on disk too; before that nothing is restamped. The result stays in memory
    /// even when its write fails (the failure is reported, the queue keeps delivering, and a
    /// restamp is not taken again); while the storage backs off it is not written unless
    /// `force`. Expired and overflow summaries go out once the disk has the removal; with
    /// `deferOverflow` the overflow count is returned for the caller to report instead.
    @discardableResult
    private func prepare(deferOverflow: Bool = false, force: Bool = false) throws -> Int {
        try load(force: force)
        let time = now()
        let config = settings()
        var seen: Set<UUID> = []
        let stamped = time >= Self.minPlausibleWallClock ? entries.map { Self.restamped($0, at: time) } : entries
        let resolvedEntries = try identityLifetime.scoped { try stamped.map { try resolved($0, proposedBody: $0.body) } }
        let live = resolvedEntries.filter { !terminal.contains($0.id) && seen.insert($0.id).inserted }
        let fresh = live.filter {
            time.timeIntervalSince($0.createdAt) <= config.maxAge || (config.maxAge == 0 && reserved.contains($0.id))
        }
        let next = Array(fresh.suffix(config.maxEntries))
        if next != entries {
            unreportedExpired += live.count - fresh.count
            unreportedOverflow += fresh.count - next.count
            // Removing entries (delivered, rejected, expired, overflowing) is a delete; restamping
            // or rebinding entries is a write.
            let operation: StorageOperation = stamped != entries || resolvedEntries != stamped ? .write : .delete
            if force || !storageBackingOff { try? persist(next, operation: operation, keepOnFailure: true) }
            else { markUnsaved(operation); adopt(next) }
        } else if unsaved != nil, force || !storageBackingOff {
            try? persist(entries, operation: unsaved, keepOnFailure: true)
        }
        var deferred = 0
        if unsaved == nil {
            if unreportedExpired > 0 { report(.dropped(.expired, count: unreportedExpired)) }
            if deferOverflow { deferred = unreportedOverflow }
            else if unreportedOverflow > 0 { report(.dropped(.overflow, count: unreportedOverflow)) }
            unreportedExpired = 0
            unreportedOverflow = 0
        }
        terminal.formIntersection(Set(entries.map(\.id)))
        cleanupAfter = nil
        return deferred
    }

    private static func restamped(_ entry: Entry, at time: Date) -> Entry {
        guard entry.createdAt > time || entry.createdAt < minPlausibleWallClock else { return entry }
        var value = entry
        value.createdAt = time
        return value
    }

    /// Writes `next` (and the preserved newer-schema elements). A failure is reported once per
    /// operation and error type until a write succeeds, as the unsaved state's operation: a
    /// pending WRITE turns a failed DELETE into that WRITE. With `keepOnFailure` the result stays
    /// in memory as unsaved state; otherwise memory is unchanged. `operation: nil` (clear, which
    /// throws to the host) is not reported.
    private func persist(_ next: [Entry], operation: StorageOperation? = .write, keepOnFailure: Bool = false) throws {
        let previous = unsaved
        if let operation { markUnsaved(operation) }
        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try write(encode(next), fileURL)
        } catch {
            if let operation {
                storageFailed(unsaved ?? operation, error)
                if keepOnFailure { adopt(next) } else { unsaved = previous }
            }
            throw error
        }
        unsaved = nil
        removalUnsaved = false
        storageSaved()
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var resource = directory
        try? resource.setResourceValues(values)
        adopt(next)
    }

    private func encode(_ next: [Entry]) throws -> Data {
        let data = try JSONEncoder().encode(next)
        guard !preserved.isEmpty else { return data }
        guard let current = try JSONSerialization.jsonObject(with: data) as? [Any] else { throw CocoaError(.coderInvalidValue) }
        return try JSONSerialization.data(withJSONObject: current + preserved)
    }

    /// Makes `next` the queue's state in memory.
    private func adopt(_ next: [Entry]) {
        let kept = Set(next.map(\.id))
        for (id, flight) in flights where flight.persisted && !kept.contains(id) { flight.task?.cancel() }
        reserved.formIntersection(kept.union(ephemeral))
        entries = next
        processLifetimes = processLifetimes.filter { kept.contains($0.key) || ephemeral.contains($0.key) }
    }

    private func storageSaved() {
        reportedStorageFailures = []
        storageFailures = 0
        storageRetryAt = 0
    }

    private func markUnsaved(_ operation: StorageOperation) {
        if unsaved != .write { unsaved = operation }
    }

    private var storageBackingOff: Bool { storageFailures > 0 && storageRetryAt > clock() }

    private func storageUnavailable() {
        log("Unable to restore or prune the event queue")
        // A storage failure waits for its backoff; anything else is looked at again shortly.
        if storageFailures == 0 { cleanupAfter = now().addingTimeInterval(5) }
    }

    private static func writeFile(_ data: Data, _ url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static func validBody(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
    }

    /// A disk failure, never taken for a network failure: one report per operation and type.
    /// Each failure in a row doubles the storage backoff (1 s … 60 s, on `clock`).
    private func storageFailed(_ operation: StorageOperation, _ error: Error) {
        storageFailures = min(storageFailures + 1, 30)
        storageRetryAt = clock() + min(60, pow(2, Double(storageFailures - 1)))
        let type = failureDescription(response: nil, error: error)
        guard reportedStorageFailures.insert("\(operation.rawValue) \(type)").inserted else { return }
        report(.storageFailure(operation, type: type))
    }

    private static func isServerFailure(_ error: Error) -> Bool {
        if case NetworkError.httpError = error { return retryable(error) }
        return false
    }

    private static func retryable(_ error: Error) -> Bool {
        EngagementTransport.isRetryable(error)
    }

    deinit {
        retryTask?.cancel()
        monitor?.cancel()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }
}

extension OfflineEventQueue.Entry {
    /// Tolerates entries written before `v` existed and ignores retired fields
    /// such as the stored `endpoint`.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        v = try container.decodeIfPresent(Int.self, forKey: .v) ?? 1
        id = try container.decode(UUID.self, forKey: .id)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        body = try container.decode(Data.self, forKey: .body)
        attempts = try container.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        serverAttempts = try container.decodeIfPresent(Int.self, forKey: .serverAttempts)
        retryAt = try container.decodeIfPresent(Date.self, forKey: .retryAt)
        networkFailure = try container.decodeIfPresent(Bool.self, forKey: .networkFailure) ?? false
        queuePause = try container.decodeIfPresent(Bool.self, forKey: .queuePause)
        identityLifetime = try container.decodeIfPresent(String.self, forKey: .identityLifetime)
        finalAnonymous = try container.decodeIfPresent(Bool.self, forKey: .finalAnonymous)
    }
}
