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
    private let write: @Sendable (Data, URL) throws -> Void
    private let settings: @Sendable () -> OfflineQueueSettings
    private let now: @Sendable () -> Date
    private let jitter: @Sendable () -> Double
    private let retrySleep: @Sendable (UInt64) async throws -> Void
    private let log: @Sendable (String) -> Void
    private let report: @Sendable (String) -> Void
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
         report: @escaping @Sendable (String) -> Void = { _ in },
         identityLifetime: EventIdentityLifetime? = nil,
         monitorFactory: @escaping @Sendable () -> NWPathMonitor? = { NWPathMonitor() },
         write: @escaping @Sendable (Data, URL) throws -> Void = { data, url in try OfflineEventQueue.writeFile(data, url) }, send: @escaping Sender) {
        self.fileURL = fileURL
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
        do { if settings().enabled { try prepare() } else { try load() }; return entries.filter { !terminal.contains($0.id) }.count }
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
                try prepare()
                let all = entries + [entry]
                let next = Array(all.suffix(settings().maxEntries))
                try persist(next)
                for _ in all.prefix(max(0, all.count - next.count)) { report("event dropped: overflow") }
            } catch {
                log("Event reserve write failed; sending online without persistence")
                report("event storage failure: reserve; sending online without persistence")
                persisted = false
            }
        }
        processLifetimes[entry.id] = lifetime.processToken
        reserved.insert(entry.id)
        if !persisted { ephemeral.insert(entry.id) }
        return Reservation(entry: entry, generation: generation, persisted: persisted)
    }

    func sendReserved(_ reservation: Reservation, body: Data, identity: EventIdentityLifetime.Snapshot? = nil, sender: Sender? = nil) async -> Delivery? {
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
            initial: true, sender: sender ?? send)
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
        loaded = true
        clearNeedsPersistence = true
        do { try persist([]); clearNeedsPersistence = false }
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
        do { try prepare() }
        catch { log("Unable to restore or prune the event queue"); cleanupAfter = now().addingTimeInterval(5); scheduleRetry(); return }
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

    private func drainEntries(force: Bool, networkRecovered: Bool) async {
        var attempted: Set<UUID> = []
        while !Task.isCancelled && settings().enabled {
            do { try prepare() }
            catch { log("Unable to restore or prune the event queue"); cleanupAfter = now().addingTimeInterval(5); return }
            guard let entry = entries.first(where: {
                !attempted.contains($0.id) && !reserved.contains($0.id) && flights[$0.id] == nil && !terminal.contains($0.id)
                    && (force || ($0.retryAt ?? .distantPast) <= now() || (networkRecovered && $0.networkFailure))
            }) else { return }
            attempted.insert(entry.id)
            _ = await attempt(entry, generation: generationToken(), persisted: true, initial: false, sender: send)
            // A permanent rejection is removed and never blocks the next event.
            // A transient failure stops the drain to avoid hammering an offline host.
            if entries.contains(where: { $0.id == entry.id }) { return }
        }
    }

    private func attempt(_ entry: Entry, generation: UInt64, persisted: Bool, initial: Bool, sender: @escaping Sender) async -> Data? {
        guard generation == generationToken(), !Task.isCancelled, flights[entry.id] == nil,
              !persisted || entries.contains(where: { $0.id == entry.id }) else { return nil }
        let result: Result<Data, Error>
        if initial {
            // Keep the live send in its caller's task: cancellation from the
            // HTTP log listener must still cancel that caller. Clear invalidates
            // its result; an online request already on the wire cannot be recalled.
            flights[entry.id] = Flight(task: nil, initial: true, persisted: persisted)
            do { result = Self.legacyResult(try await sender(entry)) }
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
                .flatMap(Self.legacyResult)
        }
        flights.removeValue(forKey: entry.id)
        guard generation == generationToken(), !persisted || entries.contains(where: { $0.id == entry.id }) else { return nil }
        switch result {
        case .success(let data):
            if !initial { queueBackoffLevel = 0 }
            if persisted { forget(entry.id) }
            return data
        case .failure(let error):
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                let outcome = Self.retryable(error) ? (persisted ? "queued" : "failed") : "rejected"
                let diagnostic = (error as? URLError).map {
                    NetworkError.transportFailure($0, method: "POST", url: Self.failingURL($0))
                } ?? error
                report("event failed (\(outcome)): " + NetworkError.diagnosticText(diagnostic))
            }
            guard persisted else { return nil }
            if Self.retryable(error) {
                if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                    var next = entries
                    if !initial, Self.isServerFailure(error) {
                        let failures = min(max(0, next[index].serverAttempts ?? 0), 5) + 1
                        if failures >= 5 {
                            log("Event dropped after five queued server failures")
                            report("event dropped: server attempt limit")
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
                    next[index].networkFailure = !Self.isServerFailure(error)
                    next[index].queuePause = true
                    if !initial { queueBackoffLevel = min(queueBackoffLevel + 1, 30) }
                    else { queueBackoffLevel = max(queueBackoffLevel, min(attempts + 1, 30)) }
                    // A refused backoff write cannot authorize a fresh identity or
                    // remove the already durable original event.
                    do { try persist(next) }
                    catch { entries = next; log("Event retry timing could not be persisted") }
                }
            } else { forget(entry.id) }
            return nil
        }
    }

    private func forget(_ id: UUID) {
        terminal.insert(id)
        do { try persist(entries.filter { $0.id != id }); terminal.remove(id) }
        catch {
            // Do not resend an acknowledged/permanently rejected event in this
            // process just because its local deletion failed.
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
        guard !eligible.isEmpty || cleanupAfter != nil else { return }
        let fallback = now().addingTimeInterval(5)
        let earliest = activeQueuePause() ?? eligible.map { terminal.contains($0.id) ? (cleanupAfter ?? fallback) : ($0.retryAt ?? fallback) }.min()
            ?? cleanupAfter ?? fallback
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

    private func load() throws {
        if clearNeedsPersistence { try persist([]); clearNeedsPersistence = false }
        guard !loaded else { return }
        let data: Data
        do { data = try Data(contentsOf: fileURL) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            entries = []
            loaded = true
            return
        }
        // Read/IO failures propagate without changing state or touching the
        // intact file. The next operation retries reading it.
        do { entries = try JSONDecoder().decode([Entry].self, from: data) }
        catch is DecodingError {
            entries = []
            loaded = true
            report("event queue corrupt_store: reset invalid data")
            do { try persist([]) } catch { log("Unable to persist the reset event queue") }
        }
        loaded = true
    }

    private func prepare() throws {
        try load()
        let time = now()
        let config = settings()
        var seen: Set<UUID> = []
        let next = try identityLifetime.scoped { try Array(entries.filter { Self.validBody($0.body) }.map {
            try resolved($0, proposedBody: $0.body)
        }.filter {
            $0.createdAt.timeIntervalSince1970.isFinite && (time.timeIntervalSince($0.createdAt) <= config.maxAge
                || (config.maxAge == 0 && reserved.contains($0.id)))
                && !terminal.contains($0.id) && seen.insert($0.id).inserted
        }.suffix(config.maxEntries)) }
        if next != entries {
            let dropped = entries.filter { entry in !next.contains(where: { $0.id == entry.id }) && !terminal.contains(entry.id) }
            try persist(next)
            for _ in dropped { report("event dropped: expired or overflow") }
        }
        terminal.formIntersection(Set(entries.map(\.id)))
        cleanupAfter = nil
    }

    private func persist(_ next: [Entry]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try write(JSONEncoder().encode(next), fileURL)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var resource = directory
        try? resource.setResourceValues(values)
        let kept = Set(next.map(\.id))
        for (id, flight) in flights where flight.persisted && !kept.contains(id) { flight.task?.cancel() }
        reserved.formIntersection(kept.union(ephemeral))
        entries = next
        processLifetimes = processLifetimes.filter { kept.contains($0.key) || ephemeral.contains($0.key) }
    }

    private static func writeFile(_ data: Data, _ url: URL) throws {
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static func validBody(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
    }

    /// Bridge until the queue classifies responses itself: a non-2xx answer
    /// takes the previous `NetworkError.httpError` path unchanged.
    private static func legacyError(_ response: EventDeliveryResponse) -> Error? {
        response.isSuccess ? nil : NetworkError.httpError(statusCode: response.status, method: "POST", url: "")
    }

    private static func legacyResult(_ response: EventDeliveryResponse) -> Result<Data, Error> {
        legacyError(response).map { .failure($0) } ?? .success(response.body)
    }

    private static func failingURL(_ error: URLError) -> String {
        error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String
            ?? (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.absoluteString ?? ""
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
