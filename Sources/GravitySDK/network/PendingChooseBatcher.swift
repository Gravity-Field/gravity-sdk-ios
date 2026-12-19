import Foundation

/// Pending-only coalescing. A flush owns its snapshot until all envelope groups
/// finish; work raised during execution starts a fresh window afterwards.
internal final class PendingChooseBatcher<Input, Output> {
    static var windowMilliseconds: Int { 10 }
    typealias Completion = (Result<Output, Error>) -> Void
    typealias Scheduler = (@escaping () -> Void) -> () -> Void
    struct Work {
        let input: Input
        let isActive: () -> Bool
        /// Serializes response adoption with last-waiter cancellation.
        let ifActive: (() -> Void) -> Void
        var onInactive: (@escaping () -> Void) -> () -> Void = { _ in {} }
    }
    struct CountMismatch: Error {
        let expected: Int
        let actual: Int
    }
    private struct Waiter {
        let id: UUID
        let presentation: Bool
        let isValid: () -> Bool
        let complete: Completion
    }
    private final class Entry {
        let input: Input
        let key: String
        let group: String
        var waiters: [Waiter]
        var inactiveObservers: [UUID: () -> Void] = [:]
        init(input: Input, key: String, group: String, waiter: Waiter) {
            self.input = input; self.key = key; self.group = group; self.waiters = [waiter]
        }
    }
    private final class Flight {
        let entries: [Entry]
        var task: Task<Void, Never>?
        init(_ entries: [Entry]) { self.entries = entries }
    }
    private let lock = NSRecursiveLock()
    private let schedule: Scheduler
    private let execute: ([Work]) async throws -> [Output]
    private var pending = [Entry]()
    private var flights = [Flight]()
    private var timer: (() -> Void)?
    private var timerToken: UUID?
    private var disposed = false

    init(schedule: @escaping Scheduler = PendingChooseBatcher.defaultSchedule,
         execute: @escaping ([Work]) async throws -> [Output]) {
        self.schedule = schedule
        self.execute = execute
    }

    static func defaultSchedule(_ action: @escaping () -> Void) -> () -> Void {
        let work = DispatchWorkItem(block: action)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(windowMilliseconds), execute: work)
        return { work.cancel() }
    }

    private func scoped<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }; return body()
    }
    var pendingCount: Int { scoped { pending.count } }
    var pendingWaiterCount: Int { scoped { pending.reduce(0) { $0 + $1.waiters.count } } }
    var isActive: Bool { scoped { timerToken != nil || !flights.isEmpty } }

    func value(input: Input, key: String, group: String, presentation: Bool, isValid: @escaping () -> Bool = { true }) async throws -> Output {
        let id = UUID()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                let accepted = scoped {
                    guard !Task.isCancelled else { return false }
                    return enqueueLocked(input: input, key: key, group: group,
                        waiter: Waiter(id: id, presentation: presentation, isValid: isValid, complete: {
                            continuation.resume(with: $0)
                        }))
                }
                if !accepted { continuation.resume(throwing: CancellationError()) }
            }
        }, onCancel: { self.cancel(id) })
    }

    func enqueue(id: UUID, input: Input, key: String, group: String, presentation: Bool,
                 isValid: @escaping () -> Bool = { true }, completion: @escaping Completion) {
        let accepted = scoped {
            enqueueLocked(input: input, key: key, group: group,
                waiter: Waiter(id: id, presentation: presentation, isValid: isValid, complete: completion))
        }
        if !accepted { completion(.failure(CancellationError())) }
    }

    private func enqueueLocked(input: Input, key: String, group: String, waiter: Waiter) -> Bool {
        guard !disposed, waiter.isValid() else { return false }
        if let entry = pending.first(where: { $0.key == key && $0.group == group }) {
            entry.waiters.append(waiter)
        } else {
            pending.append(Entry(input: input, key: key, group: group, waiter: waiter))
        }
        startTimerIfNeeded()
        return true
    }

    private func startTimerIfNeeded() {
        guard timerToken == nil, flights.isEmpty, !pending.isEmpty else { return }
        let token = UUID()
        timerToken = token
        timer = schedule { [weak self] in self?.flush(token) }
    }

    private func flush(_ token: UUID) {
        let callbacks: [() -> Void] = scoped {
            guard timerToken == token else { return [] }
            timer = nil; timerToken = nil
            let callbacks = removeWaitersLocked { !$0.isValid() }
            let snapshot = pending
            pending.removeAll()
            var groups = [[Entry]]()
            for entry in snapshot {
                if let index = groups.firstIndex(where: { $0.first?.group == entry.group }) {
                    groups[index].append(entry)
                } else { groups.append([entry]) }
            }
            flights = groups.map(Flight.init)
            for flight in flights {
                let work = flight.entries.map { entry in
                    Work(input: entry.input,
                         isActive: { self.scoped { !entry.waiters.isEmpty } },
                         ifActive: { action in self.scoped { if !entry.waiters.isEmpty { action() } } },
                         onInactive: { action in
                             let id = UUID()
                             let inactive = self.scoped {
                                 if entry.waiters.isEmpty { return true }
                                 entry.inactiveObservers[id] = action
                                 return false
                             }
                             if inactive { action() }
                             return { _ = self.scoped { entry.inactiveObservers.removeValue(forKey: id) } }
                         })
                }
                flight.task = Task {
                    let result: Result<[Output], Error>
                    do {
                        let outputs = try await self.execute(work)
                        guard outputs.count == work.count else {
                            throw CountMismatch(expected: work.count, actual: outputs.count)
                        }
                        result = .success(outputs)
                    } catch { result = .failure(error) }
                    self.complete(flight, result)
                }
            }
            return callbacks
        }
        callbacks.forEach { $0() }
    }

    private func complete(_ flight: Flight, _ result: Result<[Output], Error>) {
        let callbacks: [() -> Void] = scoped {
            flights.removeAll { $0 === flight }
            flight.task = nil
            startTimerIfNeeded()
            return flight.entries.enumerated().flatMap { index, entry -> [() -> Void] in
                let waiters = entry.waiters
                entry.waiters.removeAll()
                let value = result.map { $0[index] }
                return waiters.map { waiter in { waiter.complete(value) } }
            }
        }
        // Resuming a task can wait for its concurrent cancellation handler,
        // which takes this lock. Never resume while owning the lock.
        callbacks.forEach { $0() }
    }

    func cancel(_ id: UUID) { removeWaiters { $0.id == id } }
    func invalidatePresentations() { removeWaiters { $0.presentation } }

    private func removeWaiters(_ matches: (Waiter) -> Bool) {
        let callbacks = scoped { removeWaitersLocked(matches) }
        callbacks.forEach { $0() }
    }

    private func removeWaitersLocked(_ matches: (Waiter) -> Bool) -> [() -> Void] {
        var callbacks = [() -> Void]()
        for entry in pending + flights.flatMap(\.entries) {
            let removed = entry.waiters.filter(matches)
            entry.waiters.removeAll(where: matches)
            if entry.waiters.isEmpty {
                let observers = entry.inactiveObservers.values
                entry.inactiveObservers.removeAll()
                callbacks.append(contentsOf: observers)
            }
            callbacks.append(contentsOf: removed.map { waiter in { waiter.complete(.failure(CancellationError())) } })
        }
        pending.removeAll { $0.waiters.isEmpty }
        for flight in flights where flight.entries.allSatisfy({ $0.waiters.isEmpty }) {
            if let task = flight.task { callbacks.append { task.cancel() } }
        }
        if pending.isEmpty { timer?(); timer = nil; timerToken = nil }
        return callbacks
    }

    /// Clear only pending work; an executing snapshot retains ownership.
    func clear() {
        let callbacks = scoped { clearLocked() }
        callbacks.forEach { $0() }
    }

    private func clearLocked() -> [() -> Void] {
        timer?(); timer = nil; timerToken = nil
        let removed = pending
        pending.removeAll()
        return removed.flatMap { entry -> [() -> Void] in
            let waiters = entry.waiters
            entry.waiters.removeAll()
            return waiters.map { waiter in { waiter.complete(.failure(CancellationError())) } }
        }
    }

    /// Reject new/pending work after replacement. Already executing work keeps
    /// its waiters so an anonymous POST on the wire can finish its device session;
    /// the SDK generation checks discard its stale content result.
    func dispose() {
        let callbacks = scoped {
            disposed = true
            return clearLocked()
        }
        callbacks.forEach { $0() }
    }
}
