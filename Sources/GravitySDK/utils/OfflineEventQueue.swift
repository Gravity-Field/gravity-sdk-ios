import Foundation
import UIKit
import Network


private final class EventQueueEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0
    func read() -> UInt64 { lock.lock(); defer { lock.unlock() }; return value }
    func advance() { lock.lock(); defer { lock.unlock() }; value &+= 1 }
}

/// The route (`proxyUrl`) a queue last saw; nil is the Gravity API itself.
private final class RouteRecord: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    /// Records `route`; returns whether it differs from the one recorded before.
    func change(to route: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if value == route { return false }
        value = route
        return true
    }
}

/// Wake-ups an observer has scheduled but the queue has not finished yet.
private final class PendingWakes: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func add(_ delta: Int) { lock.lock(); defer { lock.unlock() }; value += delta }
}

/// The latest application state a lifecycle notification announced since the observers were
/// added, recorded synchronously on the posting thread. A wake-up applies the latest value, so
/// notifications that reach the actor out of order still leave the newest state; a notification
/// that came after the observers beats an initial state read before it.
private final class ForegroundSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?
    var latest: Bool? { lock.lock(); defer { lock.unlock() }; return value }
    func record(_ foreground: Bool) { lock.lock(); defer { lock.unlock() }; value = foreground }
    func reset() { lock.lock(); defer { lock.unlock() }; value = nil }
}

/// One serial disk owner and sender per API-key/section namespace. The online
/// reservation is durable even while it waits for another request's session.
internal actor OfflineEventQueue {
    /// Storage schema written into every entry as `v`.
    static let schema = 1

    /// An entry is dropped by the retry budget only once it has this many counted attempts...
    static let maxServerAttempts = 10
    /// ...and its first counted failure is at least this old (seconds).
    static let serverBudget: TimeInterval = 86_400
    /// Longest event body, in bytes (UTF-8 JSON), the queue writes to disk (row 12).
    static let maxPersistedBodyBytes = 65_536
    /// The deferred sends of one pass start at least this far apart on `clock` (row 19): at most
    /// 5 per second. An online send is not paced.
    static let paceInterval: TimeInterval = 0.2
    /// A delivery after an entry's latest refusal is evidence for at most ten minutes.
    static let evidenceWindow: TimeInterval = 600

    /// A queued `/event` body. The address is not stored: it is a route read at
    /// send time, so a changed `proxyUrl` applies to entries already queued.
    /// `attempts` counts server and local failures (never network ones); `firstServerFailureAt`
    /// is the wall time of the first counted failure once the clock is set. Pauses are not
    /// stored: they live in the queue's memory (`EventQueuePause`).
    struct Entry: Codable, Equatable, Sendable {
        let id: UUID
        var createdAt: Date
        var body: Data
        var attempts: Int = 0
        var firstServerFailureAt: Date? = nil
        var identityLifetime: String? = nil
        var finalAnonymous: Bool? = nil
        var v: Int = OfflineEventQueue.schema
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
        /// Not on disk although the queue is on (its write was refused, or the storage was
        /// backing off and the disk was not tried): a failed online send writes it once more.
        var retryWrite = false
    }
    /// `data` is the body of a 2xx answer.
    struct Delivery { let data: Data; let allowsResponse: Bool }

    private struct Flight {
        let task: Task<EventDeliveryResponse, Error>?
        let initial: Bool
        let persisted: Bool
        var sentAt: TimeInterval? = nil
    }
    /// Returns every HTTP answer; throws only for transport, cancellation and invalid address.
    typealias Sender = @Sendable (Entry) async throws -> EventDeliveryResponse

    nonisolated let fileURL: URL
    nonisolated let identityLifetime: EventIdentityLifetime
    private nonisolated let epoch = EventQueueEpoch()
    /// Advanced by `markConfigurationChange()` (a new key, section or route), on any thread.
    private nonisolated let configurationEpoch = EventQueueEpoch()
    /// The `configurationEpoch` whose change the pause has taken.
    private var appliedConfiguration: UInt64 = 0
    private nonisolated let route = RouteRecord()
    private nonisolated let pendingWakes = PendingWakes()
    private nonisolated let foregroundSignal = ForegroundSignal()
    private let send: Sender
    private let read: @Sendable (URL) throws -> Data
    private let write: @Sendable (Data, URL) throws -> Void
    private let clock: @Sendable () -> TimeInterval
    private let settings: @Sendable () -> OfflineQueueSettings
    private let now: @Sendable () -> Date
    private let jitter: @Sendable () -> Double
    private let retrySleep: @Sendable (UInt64) async throws -> Void
    /// The pace wait between deferred sends; tests inject it (`paceSleep:`) instead of sleeping.
    private let paceSleep: @Sendable (UInt64) async throws -> Void
    /// The running pace wait; the move to the background ends it (a clear or a stop cancels the
    /// pass that waits).
    private var paceTask: Task<Void, Error>?
    /// The application is in the foreground (row 18). In the background no timer is armed and a
    /// pass makes one send.
    private var foreground = true
    private let log: @Sendable (String) -> Void
    private nonisolated let report: @Sendable (QueueReport) -> Void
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
    /// Lost entries are reported once per queue instance (row 22). This load-time diagnostic
    /// has no later trigger: if its delivery fails or is rate-limited, the report is lost.
    private var unreadableReported = false
    private var namespacesSwept = false
    /// Expired and overflowing entries already removed in memory, reported once the disk has it.
    private var unreportedExpired = 0
    private var unreportedOverflow = 0
    private var entries: [Entry] = []
    struct FailureMark {
        let markedAt: TimeInterval
        let kind: EventFailureKind
        var personalStep = 0
        var retryAt: TimeInterval?
    }
    /// Failures and `/event` delivery evidence for this setup, in memory on `clock`.
    private var failureMarks: [UUID: FailureMark] = [:]
    private var lastEventDeliveredAt: TimeInterval?
    private var loaded = false
    private var processLifetimes: [UUID: UUID] = [:]
    private var clearNeedsPersistence = false
    private var reserved: Set<UUID> = []
    private var ephemeral: Set<UUID> = []
    private var flights: [UUID: Flight] = [:]
    private var terminal: Set<UUID> = []
    /// On `clock`: when entries waiting for a removal or a failed preparation are looked at again.
    private var cleanupAfter: TimeInterval?
    private var drain: (id: UUID, task: Task<Void, Never>)?
    private var retryTask: Task<Void, Never>?
    /// On `clock`: when the armed timer fires.
    private var retryDeadline: TimeInterval?
    private var retryTimerId: UUID?
    private var suspended = true
    private var observers: [NSObjectProtocol] = []
    private let monitorFactory: @Sendable () -> NWPathMonitor?
    private var monitor: NWPathMonitor?
    private var networkAvailable = false
    /// The queue's one pause, in memory on the monotonic clock (iOS decision 2). Read through
    /// `pause`, which first takes a configuration change marked on another thread.
    private var pauseState: EventQueuePause
    private var pause: EventQueuePause {
        get { applyConfigurationChanges(); return pauseState }
        set { pauseState = newValue }
    }
    /// Server and `Retry-After` incidents reported with no delivery from the queue since.
    private var reportedIncidents: Set<EventQueuePause.Kind> = []

    init(fileURL: URL, settings: @escaping @Sendable () -> OfflineQueueSettings = { OfflineQueueSettings() },
         now: @escaping @Sendable () -> Date = { Date() },
         jitter: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) },
         retrySleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
         log: @escaping @Sendable (String) -> Void = { _ in },
         report: @escaping @Sendable (QueueReport) -> Void = { _ in },
         identityLifetime: EventIdentityLifetime? = nil,
         clock: @escaping @Sendable () -> TimeInterval = { MonotonicClock.now() },
         monitorFactory: @escaping @Sendable () -> NWPathMonitor? = { NWPathMonitor() },
         paceSleep: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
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
        self.paceSleep = paceSleep
        self.log = log
        self.report = report
        self.send = send
        self.monitorFactory = monitorFactory
        self.pauseState = EventQueuePause(clock: clock, jitter: jitter)
    }

    nonisolated func generationToken() -> UInt64 { epoch.read() }

    /// An unreadable 2xx answer to an online or a queued `/event`: the repository admits the
    /// type at most once per launch; an undelivered report may be repeated by a later answer.
    nonisolated func reportUnreadableResponse(length: Int, error: String) {
        report(.unreadableResponse(length: length, error: error))
    }
    nonisolated func configurationToken() -> UInt64 { configurationEpoch.read() }

    /// A new key, section or route, marked synchronously by `setOptions` and `initialize` (any
    /// thread): a configuration answer to a send begun before this call is the old setup's and
    /// sets no pause (S9), and a configuration or network pause ends the next time the queue
    /// looks at its pause, before any later failure can start a new one.
    nonisolated func markConfigurationChange() { configurationEpoch.advance() }

    /// Records `route` (the `proxyUrl` in use, nil for the Gravity API) as the one this queue
    /// sends to; returns whether it differs from the last one it saw.
    nonisolated func routeChanged(_ route: String?) -> Bool { self.route.change(to: route) }

    /// A new key, section or route: ends a configuration or network pause (a server or
    /// `Retry-After` pause stays, every ladder keeps its step) and looks again.
    func configurationChanged() async {
        markConfigurationChange()
        await configurationMarked()
    }

    /// Takes a change already marked with `markConfigurationChange()` and looks again.
    func configurationMarked() async {
        applyConfigurationChanges()
        await wake()
    }

    private func applyConfigurationChanges() {
        let current = configurationEpoch.read()
        guard current != appliedConfiguration else { return }
        appliedConfiguration = current
        cancelRetryTimer()
        failureMarks.removeAll()
        lastEventDeliveredAt = nil
        pauseState.configurationChanged()
    }

    func pauseKindForTests() -> EventQueuePause.Kind? { pause.kind() }
    func pauseRemainingForTests() -> TimeInterval { pause.remaining() }
    func configurationEvidenceForTests() -> (marks: [UUID: FailureMark], deliveredAt: TimeInterval?) {
        applyConfigurationChanges()
        return (failureMarks, lastEventDeliveredAt)
    }
    /// Tests: what the path monitor would report.
    func networkPathChangedForTests(_ satisfied: Bool) async { await networkChanged(satisfied) }

    /// The network is evidently back (an online `/visit`, `/choose` or `/event` 2xx, the return
    /// to the foreground, a restored network path): ends a network pause only, then looks again.
    func requestSucceeded() async {
        pause.networkRecovered()
        await wake()
    }

    /// Starts the queue in the application state `foreground` (row 18) and looks at it.
    func start(foreground: Bool = true) async {
        await start(initialForeground: { foreground })
    }

    /// Starts the queue: adds the observers (an online Gravity answer, the network path, the
    /// application's move to the background and back), then reads the initial application state
    /// with `initialForeground`, which loses to any lifecycle notification posted after the
    /// observers were added, and looks at the queue. Without `UIApplication` notifications (an
    /// app extension) the queue stays in the state it starts in.
    func start(initialForeground: @Sendable () async -> Bool) async {
        suspended = false
        // Old namespaces go whether or not this queue sends (`enabled: false` included).
        sweepOldNamespaces()
        if observers.isEmpty {
            foregroundSignal.reset()
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                    object: nil, queue: nil) { [weak self] _ in self?.scheduleForeground(false) },
                center.addObserver(forName: UIApplication.willEnterForegroundNotification,
                    object: nil, queue: nil) { [weak self] _ in self?.scheduleForeground(true) },
                // Also after a launch whose initial state read said background while the scene
                // was coming up: becoming active is the foreground whatever came before.
                center.addObserver(forName: UIApplication.didBecomeActiveNotification,
                    object: nil, queue: nil) { [weak self] _ in self?.scheduleForeground(true) },
                // Posted only by online /visit, /choose and /event answers (see `makeRequest`).
                center.addObserver(forName: .gravitySDKRequestSucceeded,
                    object: nil, queue: nil) { [weak self] _ in self?.scheduleRecoveryWake() }
            ]
            if let monitor = monitorFactory() {
                monitor.pathUpdateHandler = { [weak self] path in
                    self?.scheduleNetworkChange(path.status == .satisfied)
                }
                self.monitor = monitor
                monitor.start(queue: DispatchQueue(label: "GravitySDK.event-queue.network"))
            }
        }
        let initial = await initialForeground()
        if foregroundSignal.latest == nil { applyForeground(initial) }
        await wake()
    }

    /// The application went to the background (false) or came back (true); only a change does
    /// something. In the background the timer is cancelled and none is armed, a pass stops after
    /// the send under way and a pace wait ends; a running pause keeps its end on `clock`. The
    /// return ends a network pause only (row 3) and looks again: what is left of any other
    /// pause is waited for with a timer.
    func setForeground(_ foreground: Bool) async {
        guard applyForeground(foreground) else { return }
        guard foreground else { return }
        pause.networkRecovered()
        await wake()
    }

    /// Records the application state; returns whether it changed. Going to the background stops
    /// the timer and the pace wait.
    @discardableResult
    private func applyForeground(_ value: Bool) -> Bool {
        guard foreground != value else { return false }
        foreground = value
        if !value {
            cancelRetryTimer()
            paceTask?.cancel()
        }
        return true
    }

    private func cancelRetryTimer() {
        retryTask?.cancel()
        retryTask = nil
        retryTimerId = nil
        retryDeadline = nil
    }

    /// Tests: a queue timer is armed.
    var hasRetryTimerForTests: Bool { retryTask != nil }
    /// Tests: the queue takes the application for being in the foreground.
    var isForegroundForTests: Bool { foreground }

    /// Counted synchronously, so a test that posts and then waits for `isIdleForTests`
    /// cannot miss a wake-up that has not reached the actor yet.
    private nonisolated func scheduleRecoveryWake() {
        scheduleWake { await $0.requestSucceeded() }
    }

    /// A lifecycle notification: recorded at once, applied as the latest state recorded.
    private nonisolated func scheduleForeground(_ foreground: Bool) {
        foregroundSignal.record(foreground)
        scheduleWake { queue in
            if let latest = queue.foregroundSignal.latest { await queue.setForeground(latest) }
        }
    }

    private nonisolated func scheduleNetworkChange(_ available: Bool) {
        scheduleWake { await $0.networkChanged(available) }
    }

    /// Runs `work` on the queue, counted in `pendingWakes` until it ends (`isIdleForTests`).
    private nonisolated func scheduleWake(_ work: @escaping @Sendable (OfflineEventQueue) async -> Void) {
        let pending = pendingWakes
        pending.add(1)
        Task { [weak self] in
            if let self { await work(self) }
            pending.add(-1)
        }
    }

    /// Tests: no scheduled wake-up, drain or send is still running (a pending timer is allowed).
    func isIdleForTests() -> Bool { pendingWakes.count == 0 && drain == nil && flights.isEmpty }

    func stop() async {
        suspended = true
        cancelRetryTimer()
        paceTask?.cancel()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        monitor?.cancel()
        monitor = nil
        // The next start's monitor reports the path afresh: its first satisfied path is a recovery.
        networkAvailable = false
        drain?.task.cancel()
        for flight in flights.values where !flight.initial { flight.task?.cancel() }
        if let drain { await drain.task.value }
    }

    private func networkChanged(_ available: Bool) async {
        let restored = available && !networkAvailable
        networkAvailable = available
        if restored { await requestSucceeded() }
    }

    /// Settings changed (enabled, limits): the queue looks again; only a network pause ends.
    /// Not a host flush: every other pause and a storage backoff are respected.
    func settingsChanged() async {
        pause.networkRecovered()
        cancelRetryTimer()
        if !suspended { await runDrain(force: false) }
    }

    func pendingCount() -> Int {
        do { if settings().enabled { try prepare(force: true) } else { try load(force: true) }; return entries.filter { !terminal.contains($0.id) }.count }
        catch { log("Unable to read or prune the event queue"); return 0 }
    }

    /// Writes a new event to disk and holds it out of the queue's passes for its online send.
    /// It is not written, and gets one online attempt only, while the queue is off or when its
    /// body is over `maxPersistedBodyBytes` (`.bodyTooLarge` at most once per launch under the
    /// repository's limiter; an undelivered report may repeat). When the write is refused, or
    /// the storage backs off after a failure (the disk is not tried before a send that may
    /// well succeed), it gets one online attempt and, if that fails, one more write (row 20).
    func reserve(body: Data, generation: UInt64, identity: EventIdentityLifetime.Snapshot? = nil) -> Reservation? {
        guard !Task.isCancelled, generation == generationToken() else { return nil }
        var entry = Entry(id: UUID(), createdAt: now(), body: body)
        let lifetime = identity ?? identityLifetime.snapshot()
        entry.identityLifetime = lifetime.token
        var persisted = settings().enabled
        var retryWrite = false
        if persisted {
            if !Self.fitsOnDisk(body) {
                report(.bodyTooLarge)
                persisted = false
            } else {
                guard Self.validBody(body) else { return nil }
                if storageBackingOff {
                    // The failure is reported already; the disk is tried again after the backoff.
                    log("Event queue storage backing off; sending online without persistence")
                    persisted = false
                    retryWrite = true
                } else {
                    do { try persistNew(entry, force: false) }
                    catch {
                        // The failed read or write has been reported where it happened.
                        log("Event reserve write failed; sending online without persistence")
                        persisted = false
                        retryWrite = true
                    }
                }
            }
        }
        processLifetimes[entry.id] = lifetime.processToken
        reserved.insert(entry.id)
        if !persisted { ephemeral.insert(entry.id) }
        return Reservation(entry: entry, generation: generation, persisted: persisted, retryWrite: retryWrite)
    }

    /// Writes `entry` behind the queue's entries, pruning first, with one overflow summary for
    /// both. One write at most: when the prune's own write of unsaved state fails, the entry is
    /// not tried on the same failing disk again. Throws when it is not on disk.
    private func persistNew(_ entry: Entry, force: Bool) throws {
        let pruned = try prepare(deferOverflow: true, force: force)
        guard unsaved == nil else { throw StorageBackoff() }
        let all = entries + [entry]
        let next = Array(all.suffix(settings().maxEntries))
        do { try persist(next) }
        catch { unreportedOverflow += pruned; throw error }
        let overflow = pruned + all.count - next.count
        if overflow > 0 { report(.dropped(.overflow, count: overflow)) }
    }

    /// Row 20: the one more write of an online event that is not on disk, after a send the queue
    /// would retry. It is tried even while the storage backs off, as every such event gets it.
    /// Not after a `clear()` during the send (another generation), nor while the queue is off,
    /// nor for a body that binding the user made too large (S5). True when the entry is in the
    /// queue now; a refused write is reported once per type as usual.
    private func writeAgain(_ entry: Entry, generation: UInt64, process: UUID) -> Bool {
        guard generation == generationToken(), settings().enabled else { return false }
        guard Self.fitsOnDisk(entry.body) else { report(.bodyTooLarge); return false }
        do { try persistNew(entry, force: true) }
        catch { log("Event could not be written after its online attempt"); return false }
        guard entries.contains(where: { $0.id == entry.id }) else { return false }
        processLifetimes[entry.id] = process
        return true
    }

    /// The body is measured in bytes: UTF-8 JSON, as sent.
    private static func fitsOnDisk(_ body: Data) -> Bool { body.count <= maxPersistedBodyBytes }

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
        let rewrite = !reservation.persisted && reservation.retryWrite ? liveIdentity.processToken : nil
        let outcome = await attempt(entry, generation: reservation.generation, persisted: reservation.persisted,
            initial: true, sender: sender ?? send, rewriteProcess: rewrite, drops: &drops)
        scheduleRetry()
        guard let response = outcome.body else { return nil }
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
        // Row 12: a body that binding made too large is sent bound, online or on replay, while
        // the disk keeps the entry as it was (it fitted when it was written).
        if value != entries[index], !Self.fitsOnDisk(value.body) { return value }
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

    /// Empties this namespace for good, entries of a newer schema included; an answer to a send
    /// already on the wire is ignored. Ends a network or configuration pause and restarts their
    /// ladders; a server or `Retry-After` pause keeps its end and step. Throws
    /// `OfflineQueueError.storageUnavailable` when the empty state could not be written.
    func clear() throws {
        epoch.advance()
        cancelRetryTimer()
        drain?.task.cancel()
        flights.values.forEach { $0.task?.cancel() }
        reserved = []
        ephemeral = []
        terminal = []
        entries = []
        failureMarks.removeAll()
        lastEventDeliveredAt = nil
        // A network or configuration pause ends; a server pause is the server's request and stays.
        pause.liftClientPauses()
        processLifetimes = [:]
        preserved = []
        // Drops found before the clear go out now, so no later summary seems to follow it.
        if unreportedExpired > 0 { report(.dropped(.expired, count: unreportedExpired)) }
        if unreportedOverflow > 0 { report(.dropped(.overflow, count: unreportedOverflow)) }
        unreportedExpired = 0
        unreportedOverflow = 0
        loaded = true
        clearNeedsPersistence = true
        // The host gets the failure as a thrown error; it is not reported.
        do { try persist([], operation: nil); clearNeedsPersistence = false }
        catch { log("Event queue clear could not be persisted"); throw OfflineQueueError.storageUnavailable }
    }

    /// The host's flush: a network, server or configuration pause ends (every ladder keeps its
    /// step), then one pass runs. A `Retry-After` pause stays and nothing is sent. A disabled
    /// queue returns before touching any pause. Personal retry times are ignored; their steps
    /// and the unmarked-first selection order stay.
    func flush() async {
        guard settings().enabled else { return }
        guard pause.liftForFlush() else { return }
        await runDrain(force: true)
    }

    private func wake() async {
        guard !suspended else { return }
        await runDrain(force: false)
    }

    /// `force` is a host call: the storage is read and written even while it backs off.
    private func runDrain(force: Bool) async {
        guard settings().enabled, force || !suspended else { return }
        if let current = drain {
            await current.task.value
            // A joined drain may have made its final scan before this wake's
            // entries became eligible. Recheck instead of losing that wake.
            if drain?.id == current.id { drain = nil }
            await runDrain(force: force)
            return
        }
        do { try prepare(force: force) }
        catch { storageUnavailable(); scheduleRetry(); return }
        if pause.remaining() > 0 {
            scheduleRetry()
            return
        }
        cancelRetryTimer()
        let id = UUID()
        let task = Task { await self.drainEntries(force: force) }
        drain = (id, task)
        await task.value
        if drain?.id == id { drain = nil; scheduleRetry() }
    }

    /// One pass. The drops of its sends go out as one summary per reason and status when the
    /// pass ends, however it ends (done, stopped, cleared, cancelled or in the background).
    /// A pass picks the oldest eligible unmarked entry, then marked entries in age order,
    /// until one fails or a pause begins: after a network, server
    /// or local failure the entry stays and the pass stops; a delivered, rejected or damaged
    /// entry, or one dropped by the retry budget, leaves and the pass goes on (S7).
    /// Sends start at least `paceInterval` apart on `clock` (row 19); the wait is not a pause.
    /// In the background the pass stops after one send (row 18), checked before each send.
    private func drainEntries(force: Bool) async {
        var drops = DropSummary()
        defer { drops.take().forEach(report) }
        var attempted: Set<UUID> = []
        var sent = false
        // When the previous send of this pass began, on `clock`.
        var lastSendAt: TimeInterval?
        while !Task.isCancelled && settings().enabled {
            if sent && !foreground { return }
            do { try prepare(force: force) }
            catch { storageUnavailable(); return }
            // Only rewrites (restamp, attempts) may stay unsaved while sending.
            if removalUnsaved { return }
            if pause.remaining() > 0 { return }
            let eligible = entries.filter {
                !attempted.contains($0.id) && !reserved.contains($0.id) && flights[$0.id] == nil && !terminal.contains($0.id)
                    && (force || (failureMarks[$0.id]?.retryAt ?? -.infinity) <= clock())
            }
            guard let entry = eligible.first(where: { failureMarks[$0.id] == nil }) ?? eligible.first else { return }
            if let wait = paceWait(since: lastSendAt) {
                await waitForPace(wait)
                // The interval is over, even by a clock that stood still or moved back. What
                // changed meanwhile (a pause, a clear, the background) is looked at from the top.
                lastSendAt = nil
                continue
            }
            attempted.insert(entry.id)
            sent = true
            lastSendAt = clock()
            let outcome = await attempt(entry, generation: generationToken(), persisted: true, initial: false, sender: send, drops: &drops)
            if !outcome.goOn && entries.contains(where: { $0.id == entry.id }) { return }
        }
    }

    /// What is left of `paceInterval` since `lastSendAt`, in nanoseconds, or nil when nothing is;
    /// a clock that moved back waits the interval, no longer.
    private func paceWait(since lastSendAt: TimeInterval?) -> UInt64? {
        guard let lastSendAt else { return nil }
        let elapsed = clock() - lastSendAt
        let left = elapsed < 0 ? Self.paceInterval : Self.paceInterval - elapsed
        guard left > 0 else { return nil }
        return max(1, UInt64((left * 1_000_000_000).rounded()))
    }

    /// Sleeps `nanos` with `paceSleep`, or less when the app goes to the background or the pass
    /// is cancelled (clear, stop). Not in the background at all.
    private func waitForPace(_ nanos: UInt64) async {
        guard foreground else { return }
        let task = Task<Void, Error> { [paceSleep] in try await paceSleep(nanos) }
        paceTask = task
        await withTaskCancellationHandler(operation: { _ = await task.result }, onCancel: { task.cancel() })
        if paceTask == task { paceTask = nil }
    }

    /// The result of one send: the 2xx body, and whether a pass goes on although the entry
    /// stayed (a configuration answer to the old setup).
    private struct AttemptOutcome {
        var body: Data?
        var goOn = false
    }

    /// `rewriteProcess` (its process token) is set for an online event not on disk whose write
    /// failed or waited for the storage backoff: a failure the queue would retry (anything but a
    /// delivery or a rejection) writes it once more (`writeAgain`), and
    /// the failure then counts as the online attempt of a queued entry; otherwise it is
    /// reported as a send outside the queue, so it is reported once either way.
    private func attempt(_ entry: Entry, generation: UInt64, persisted: Bool, initial: Bool, sender: @escaping Sender,
                         rewriteProcess: UUID? = nil, drops: inout DropSummary) async -> AttemptOutcome {
        guard generation == generationToken(), !Task.isCancelled, flights[entry.id] == nil,
              !persisted || entries.contains(where: { $0.id == entry.id }) else { return AttemptOutcome() }
        // A configuration answer to a send begun before a new key, section or route is stale.
        let configuration = configurationEpoch.read()
        let result: Result<EventDeliveryResponse, Error>
        if initial {
            // Keep the live send in its caller's task: cancellation from the
            // HTTP log listener must still cancel that caller. Clear invalidates
            // its result; an online request already on the wire cannot be recalled.
            flights[entry.id] = Flight(task: nil, initial: true, persisted: persisted, sentAt: clock())
            do { result = .success(try await sender(entry)) }
            catch { result = .failure(error) }
        } else {
            let task = Task<EventDeliveryResponse, Error> {
                try Task.checkCancellation()
                guard generation == self.generationToken(), self.entries.contains(where: { $0.id == entry.id }) else {
                    throw CancellationError()
                }
                self.flights[entry.id]?.sentAt = self.clock()
                return try await sender(entry)
            }
            flights[entry.id] = Flight(task: task, initial: false, persisted: persisted)
            result = await withTaskCancellationHandler(operation: { await task.result }, onCancel: { task.cancel() })
        }
        let sentAt = flights.removeValue(forKey: entry.id)?.sentAt
        let deferred = !initial
        let current = generation == generationToken() && (!persisted || entries.contains(where: { $0.id == entry.id }))
        if case .failure(let error) = result, ReportPolicy.isCancellation(error) {
            // The answer is unknown: wait like for the network and count nothing (S13).
            if current, persisted, deferred { pause.network() }
            return AttemptOutcome()
        }
        let response: EventDeliveryResponse?
        let failureError: Error?
        switch result {
        case .success(let value): response = value; failureError = nil
        case .failure(let error): response = nil; failureError = error
        }
        let notSent = failureError as? EventNotSent
        let damaged = failureError is DamagedEntry
        // Classified once; nil for a delivery and for a send that never went on the wire.
        let failure = notSent != nil ? nil : EventDeliveryClassifier.classify(response: response, error: failureError, now: now())
        let description = failureDescription(response: response, error: failureError)
        guard current else {
            // Clear invalidates the answer. Eviction of an online entry preserves the server's
            // outcome, while keeping the caller's previous nil-response semantics.
            if let failure, !damaged { reportDeviceFailure(failure, description: description) }
            if initial, generation == generationToken() {
                if response != nil, failure == nil, let sentAt {
                    recordDelivery(sentAt: sentAt, configuration: configuration, deferred: false)
                } else if let failure, !damaged, failure.kind == .server || failure.kind == .local {
                    pause.server(overload: failure.overload)
                    if failure.kind == .server {
                        reportIncident(.server, status: failure.status, retryAfter: nil)
                    }
                }
            }
            return AttemptOutcome()
        }
        // Whether the entry is in the queue now: a refused write may just have been made up for.
        // The queue would keep it after anything but a delivery or a rejection.
        var queued = persisted
        if !queued, let rewriteProcess, !damaged, notSent != nil || (failure.map { $0.kind != .rejected } ?? false),
           writeAgain(entry, generation: generation, process: rewriteProcess) {
            queued = true
        }
        if let notSent {
            // Row 17: nothing went on the wire, so this is no attempt; wait like for the network.
            // A disk failure behind it is reported once per type (S3, row 20).
            if Self.isStorageError(notSent.cause) { storageFailureNoticed(.write, notSent.cause) }
            if queued, deferred || pause.kind() == nil { pause.network() }
            return AttemptOutcome()
        }
        if queued, damaged {
            // Not a delivery failure: the stored body cannot be sent. Skip it for good.
            forget(entry.id)
            entriesLost(1)
            return AttemptOutcome()
        }
        guard let failure else {
            if queued { forget(entry.id) }
            if let sentAt { recordDelivery(sentAt: sentAt, configuration: configuration, deferred: deferred) }
            return AttemptOutcome(body: response?.body)
        }
        // A failed attempt alone is never reported: network failures are silent, TLS is one
        // shared warning, a non-personal local failure is reported by type, drops go into the summary.
        guard queued else {
            reportUnqueued(failure, description: description, queueTried: rewriteProcess != nil, drops: &drops)
            return AttemptOutcome()
        }
        if failure.kind != .local { reportDeviceFailure(failure, description: description) }
        switch failure.kind {
        case .network:
            // Online callers share one pause: an online network failure only pauses an idle queue,
            // and never shortens or replaces another pause.
            if deferred || pause.kind() == nil { pause.network() }
        case .rejected:
            drops.add(.rejected, status: failure.status, error: description)
            forget(entry.id)
        case .retryAfter:
            // The server said how long to wait: no attempt of the entry (row 4), online either.
            let wait = failure.retryAfter ?? EventDeliveryClassifier.minRetryAfter
            pause.retryAfter(wait)
            reportIncident(.retryAfter, status: failure.status, retryAfter: wait)
        case .configuration:
            // The first refusal keeps an online or queued event (decision 5). A repeated
            // refusal after another /event was delivered recently rejects only this entry.
            // Take a change marked meanwhile first, then compare with what was taken: a change
            // marked after the comparison cannot slip under this pause.
            applyConfigurationChanges()
            guard appliedConfiguration == configuration else {
                // The key, section or route changed while this was on the wire: the new setup is
                // tried at once. A pass goes on; an online entry waits for the woken pass (S9).
                return AttemptOutcome(goOn: true)
            }
            let time = clock()
            if let mark = failureMarks[entry.id], let delivered = lastEventDeliveredAt,
               delivered > mark.markedAt, time - delivered <= Self.evidenceWindow {
                drops.add(.rejected, status: failure.status, error: description)
                forget(entry.id)
                return AttemptOutcome()
            }
            failureMarks[entry.id] = FailureMark(markedAt: time, kind: failure.kind,
                personalStep: failureMarks[entry.id]?.personalStep ?? 0)
            pauseState.configuration()
            // Only while this pause is the one running. The repository admits the type at
            // most once per launch, allowing a later pause to repeat an undelivered report.
            if pause.kind() == .configuration {
                report(.configurationPause(status: failure.status ?? 0))
            }
        case .server, .local:
            if failure.overload {
                if countFailure(entry.id, description: description, drops: &drops) { return AttemptOutcome() }
                // Preserve what was learned about the entry, but shared backpressure replaces
                // its personal deadline and cannot be cut short by a delivered event.
                failureMarks[entry.id]?.retryAt = nil
                pause.server(overload: true)
                if !deferred { reportIncident(.server, status: failure.status, retryAfter: nil) }
                return AttemptOutcome()
            }
            applyConfigurationChanges()
            let currentConfiguration = appliedConfiguration == configuration
            let time = clock()
            let previous = currentConfiguration ? failureMarks[entry.id] : nil
            let freshEvidence = lastEventDeliveredAt.map { time - $0 <= Self.evidenceWindow } ?? false
            let sandwich = previous.map { mark in lastEventDeliveredAt.map { $0 > mark.markedAt } ?? false } ?? false
            let sticky = previous.map { ($0.kind == .server || $0.kind == .local) && $0.personalStep > 0 } ?? false
            let personal = currentConfiguration && freshEvidence && (sandwich || sticky)
            if !personal { reportDeviceFailure(failure, description: description) }
            if countFailure(entry.id, description: description, drops: &drops) {
                if personal { reportDeviceFailure(failure, description: description) }
                return AttemptOutcome()
            }
            if currentConfiguration {
                var mark = FailureMark(markedAt: time, kind: failure.kind, personalStep: previous?.personalStep ?? 0)
                if personal {
                    mark.retryAt = time + pauseState.serverDelay(step: mark.personalStep)
                    mark.personalStep = min(mark.personalStep + 1, EventQueuePause.serverSteps.count - 1)
                    failureMarks[entry.id] = mark
                    return AttemptOutcome(goOn: true)
                }
                failureMarks[entry.id] = mark
            }
            // A stale configuration skips only the per-entry state: the failure still counts,
            // reports and pauses the queue by the original server/local rule.
            // A running server pause keeps its step and end; a longer pause of another kind stays.
            pause.server()
            // One warning per incident, for an online server answer, while the server pause runs.
            if !deferred, failure.kind != .local {
                reportIncident(.server, status: failure.status, retryAfter: nil)
            }
        }
        return AttemptOutcome()
    }

    /// A late answer is evidence of the request's send time, and cannot recover a newer pause.
    private func recordDelivery(sentAt: TimeInterval, configuration: UInt64, deferred: Bool) {
        let kind = pause.kind()
        guard appliedConfiguration == configuration else { return }
        lastEventDeliveredAt = max(lastEventDeliveredAt ?? sentAt, sentAt)
        let liftsPause = pause.endsOnEventDelivery(sentAt: sentAt)
        if liftsPause || (deferred && kind != .server && kind != .configuration) {
            pause.delivered()
            reportedIncidents.removeAll()
        }
        if liftsPause { scheduleWake { await $0.wake() } }
    }

    /// Reports the device part of a failure; personal retries that keep the entry skip this report:
    /// a TLS failure is the shared `.tls` warning, a local failure is reported by its type.
    private func reportDeviceFailure(_ failure: EventFailure, description: String) {
        if failure.tls { report(.tls) }
        if failure.kind == .local { report(.localFailure(type: description)) }
    }

    /// One `.serverIncident` per incident of `kind`, and only while a pause of that kind runs: a
    /// longer pause of another kind masks it (S11). A delivery from the queue ends the incident.
    private func reportIncident(_ kind: EventQueuePause.Kind, status: Int?, retryAfter: TimeInterval?) {
        guard pause.kind() == kind, reportedIncidents.insert(kind).inserted else { return }
        report(.serverIncident(status: status, retryAfter: retryAfter))
    }

    /// Counts a server or local failure against the stored entry `id`: one more attempt and,
    /// once the wall clock is set (`WallClock.isPlausible`), its first failure time when it has
    /// none, has one in the future (the clock moved back) or one from before the clock was set.
    /// While the clock is not set the time is left alone and the budget is not checked, so no
    /// budget runs from a bogus time. Returns true when the budget is spent (at least
    /// `maxServerAttempts` attempts and `serverBudget` since the first failure): the entry is
    /// dropped into `drops` and no pause follows.
    private func countFailure(_ id: UUID, description: String, drops: inout DropSummary) -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return false }
        let time = now()
        var value = entries[index]
        value.attempts = max(0, value.attempts) < Int.max ? max(0, value.attempts) + 1 : Int.max
        if WallClock.isPlausible(time) {
            if let stamp = WallClock.restamped(value.firstServerFailureAt, at: time) { value.firstServerFailureAt = stamp }
            if value.attempts >= Self.maxServerAttempts, let first = value.firstServerFailureAt,
               time.timeIntervalSince(first) >= Self.serverBudget {
                log("Event dropped after its retry budget")
                drops.add(.retryBudget, error: description)
                forget(id)
                return true
            }
        }
        var next = entries
        next[index] = value
        // A refused write keeps the count in memory as unsaved state; it is reported once.
        do { try persist(next, keepOnFailure: true) }
        catch { log("Event attempt count could not be persisted") }
        return false
    }

    /// An online send that is not in the queue (queue off, body too large, write refused and not
    /// made up for): reported by the general rules, without a pause or an attempt count. A
    /// rejection goes into the drop summary only when the queue tried to hold the event
    /// (`queueTried`: its write was refused); without the queue nothing was dropped from it, so
    /// it is the rejected event's own report.
    private func reportUnqueued(_ failure: EventFailure, description: String, queueTried: Bool, drops: inout DropSummary) {
        switch failure.kind {
        case .network, .local:
            reportDeviceFailure(failure, description: description)
        case .server, .retryAfter:
            report(.serverIncident(status: failure.status, retryAfter: failure.retryAfter))
        case .configuration:
            report(.configurationRefused(status: failure.status ?? 0))
        case .rejected:
            if queueTried { drops.add(.rejected, status: failure.status, error: description) }
            else { report(.rejectedOutsideQueue(status: failure.status, error: description)) }
        }
    }

    /// Removes a delivered, rejected, damaged or spent entry. A refused removal (row 21) is one
    /// `.storageFailure(.delete, …)` warning (a WRITE when a rewrite is unsaved too, never both).
    /// The repository limits delivered reports per type; the entry is not sent again here.
    private func forget(_ id: UUID) {
        failureMarks.removeValue(forKey: id)
        terminal.insert(id)
        do { try persist(entries.filter { $0.id != id }, operation: .delete, keepOnFailure: true); terminal.remove(id) }
        catch {
            // Do not resend an acknowledged/permanently rejected event in this process just
            // because its local deletion failed. It leaves memory now, so any later successful
            // write (another flight's retry time, a reserve) also removes it from disk.
            removalUnsaved = true
            cleanupAfter = clock() + 5
            log("Delivered or rejected event could not be removed from storage")
        }
    }

    /// Arms the one timer, on `clock`, for the end of the pause, the earliest personal retry,
    /// a pending cleanup or the end of the storage backoff, at most 1080 s ahead. An eligible
    /// entry waiting without a pause or personal deadline gets a short fallback.
    /// None in the background (row 18): the return looks again and arms it for what is left.
    private func scheduleRetry() {
        guard !suspended, foreground, settings().enabled else { return }
        let time = clock()
        let eligible = entries.filter { !reserved.contains($0.id) && flights[$0.id] == nil }
        var candidates: [TimeInterval] = []
        if !eligible.isEmpty || cleanupAfter != nil {
            let left = pause.remaining()
            if left > 0 {
                // The shared pause wins over every personal deadline, including one due sooner.
                candidates.append(time + left)
            } else {
                if let cleanupAfter { candidates.append(cleanupAfter) }
                if let next = eligible.map({ failureMarks[$0.id]?.retryAt ?? time }).min() {
                    candidates.append(next > time ? next : cleanupAfter ?? time + 5)
                }
            }
        }
        // An unread file or unsaved state is tried again when the storage backoff ends.
        if storageFailures > 0, !loaded || unsaved != nil {
            candidates.append(max(time, storageRetryAt))
        }
        guard let earliest = candidates.min() else { return }
        if retryTask != nil, retryDeadline == earliest { return }
        retryTask?.cancel()
        retryDeadline = earliest
        let timerId = UUID()
        retryTimerId = timerId
        let delay = max(0, min(1080, earliest - time))
        let nanos = UInt64((delay * 1_000_000_000).rounded(.up))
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
        sweepOldNamespaces()
        if !force, storageBackingOff { throw StorageBackoff() }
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
    /// at `start` or the first load, whether the queue is enabled or not, those at least as old as the
    /// delivery TTL are deleted; this file and the files
    /// of queues open in this process stay. Deletion failures are ignored. Nothing is deleted while
    /// the clock is not set. Once it is, a file last changed before it was set or in the future
    /// gets the current time as its modification date and is kept, so it expires one TTL later.
    private func sweepOldNamespaces() {
        guard !namespacesSwept else { return }
        namespacesSwept = true
        let time = now()
        guard WallClock.isPlausible(time) else { return }
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let urls = try? manager.contentsOfDirectory(at: fileURL.deletingLastPathComponent(),
                                                          includingPropertiesForKeys: keys) else { return }
        let kept = Set(([fileURL] + EventQueueRegistry.liveFileURLs()).map { $0.resolvingSymlinksInPath().path })
        let maxAge = settings().maxAge
        for url in urls where Self.isNamespaceFile(url.lastPathComponent) && !kept.contains(url.resolvingSymlinksInPath().path) {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  let modified = values.contentModificationDate else { continue }
            if let stamp = WallClock.restamped(modified, at: time) {
                try? manager.setAttributes([.modificationDate: stamp], ofItemAtPath: url.path)
                continue
            }
            guard time.timeIntervalSince(modified) >= maxAge else { continue }
            try? manager.removeItem(at: url)
        }
    }

    /// `^[0-9a-f]{64}\.json$`: SHA-256 of API key and section.
    static func isNamespaceFile(_ name: String) -> Bool {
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
        let stamped = entries.map { Self.restamped($0, at: time) }
        let resolvedEntries = try identityLifetime.scoped { try stamped.map { try resolved($0, proposedBody: $0.body) } }
        let live = resolvedEntries.filter { !terminal.contains($0.id) && seen.insert($0.id).inserted }
        let fresh = live.filter { time.timeIntervalSince($0.createdAt) < config.maxAge }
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
        guard let stamp = WallClock.restamped(entry.createdAt, at: time) else { return entry }
        var value = entry
        value.createdAt = stamp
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
        failureMarks = failureMarks.filter { kept.contains($0.key) }
        processLifetimes = processLifetimes.filter { kept.contains($0.key) || ephemeral.contains($0.key) }
    }

    private func storageSaved() {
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
        if storageFailures == 0 { cleanupAfter = clock() + 5 }
    }

    private static func writeFile(_ data: Data, _ url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static func validBody(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
    }

    /// A disk failure, never taken for a network failure: the repository limits its report type.
    /// Each failure in a row doubles the storage backoff (1 s … 60 s, on `clock`).
    private func storageFailed(_ operation: StorageOperation, _ error: Error) {
        storageFailures = min(storageFailures + 1, 30)
        storageRetryAt = clock() + min(60, pow(2, Double(storageFailures - 1)))
        storageFailureNoticed(operation, error)
    }

    /// Hands each disk failure to the repository so an undelivered report can retry.
    private func storageFailureNoticed(_ operation: StorageOperation, _ error: Error) {
        let type = failureDescription(response: nil, error: error)
        report(.storageFailure(operation, type: type))
    }

    /// A disk failure: the queue's own storage error, a Cocoa file error, or a POSIX error that
    /// is not a socket error. Other Cocoa errors (JSON serialization, 3840) are not the disk.
    private static func isStorageError(_ error: Error) -> Bool {
        if error is OfflineQueueError { return true }
        if let cocoa = error as? CocoaError { return cocoa.isFileError }
        return (error as NSError).domain == NSPOSIXErrorDomain && !ReportPolicy.isNetwork(error)
    }

    deinit {
        retryTask?.cancel()
        monitor?.cancel()
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }
}

extension OfflineEventQueue.Entry {
    /// Tolerates entries written before `v` existed and ignores retired fields such as the
    /// stored `endpoint` and the stored pause (`serverAttempts`, `retryAt`, `networkFailure`,
    /// `queuePause`).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        v = try container.decodeIfPresent(Int.self, forKey: .v) ?? 1
        id = try container.decode(UUID.self, forKey: .id)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        body = try container.decode(Data.self, forKey: .body)
        attempts = try container.decodeIfPresent(Int.self, forKey: .attempts) ?? 0
        firstServerFailureAt = try container.decodeIfPresent(Date.self, forKey: .firstServerFailureAt)
        identityLifetime = try container.decodeIfPresent(String.self, forKey: .identityLifetime)
        finalAnonymous = try container.decodeIfPresent(Bool.self, forKey: .finalAnonymous)
    }
}
