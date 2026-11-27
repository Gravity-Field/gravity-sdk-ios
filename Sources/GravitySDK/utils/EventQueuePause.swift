import Foundation

/// The one pause of the `/event` queue, on a monotonic `clock` (seconds), with its own ladder
/// per kind. It lives in memory only: a restart may send once more (iOS decision 2).
///
/// A delay is `base * (0.8 + 0.4 * jitter())`, rounded to milliseconds, then the ladder's cap
/// (the network ladder has none); a `Retry-After` pause waits exactly what the server asked for.
/// A new pause never cuts a longer running one short: the deadline that comes later stays, with
/// its kind. Two exceptions: a running pause of the same kind keeps its step and its end (a later
/// `Retry-After` extends one), and a server answer always replaces a network pause (the network
/// is evidently back). A ladder moves one step each time its pause starts; only a delivery from
/// the queue or an online /event ending a server/configuration pause restarts those ladders.
/// A delivery from an old configuration or during an overload pause does not reset the ladders.
/// What is left of a pause is never
/// more than its cap, even after the clock moved back.
///
/// Not thread-safe: the queue actor owns it.
internal struct EventQueuePause {
    enum Kind: Equatable { case network, server, retryAfter, configuration }

    static let networkSteps: [TimeInterval] = [5, 15, 45, 120, 300, 900]
    static let serverSteps: [TimeInterval] = [5, 15, 45, 120, 300, 900, 1800]
    static let serverCap: TimeInterval = 1800
    static let configurationSteps: [TimeInterval] = [60, 120, 300, 900, 1800, 3600]
    static let configurationCap: TimeInterval = 3600
    /// What is left of a network or `Retry-After` pause is capped by the longest `Retry-After`.
    static let remainingCap: TimeInterval = EventDeliveryClassifier.maxRetryAfter

    private let clock: @Sendable () -> TimeInterval
    private let jitter: @Sendable () -> Double
    private var current: Kind?
    private var startedAt: TimeInterval?
    private var deadline: TimeInterval = 0
    private var networkStep = 0
    private var serverStep = 0
    /// An overload answer can also belong to a longer running configuration pause.
    private var overloadPause = false
    private var configurationStep = 0

    init(clock: @escaping @Sendable () -> TimeInterval, jitter: @escaping @Sendable () -> Double) {
        self.clock = clock
        self.jitter = jitter
    }

    /// The running pause, or nil once it has ended.
    mutating func kind() -> Kind? {
        settle(clock())
        return current
    }

    /// How long the queue still waits, in seconds; 0 when no pause is running.
    mutating func remaining() -> TimeInterval {
        let now = clock()
        settle(now)
        return current == nil ? 0 : deadline - now
    }

    /// A network failure: the request did not reach the server.
    mutating func network() {
        let delay = delay(Self.networkSteps, networkStep, cap: nil)
        if begin(.network, delay) { networkStep = next(networkStep, Self.networkSteps) }
    }

    /// A server failure (408, 429 or 5xx without `Retry-After`) or a local failure.
    mutating func server(overload: Bool = false) {
        let running = kind()
        let delay = delay(Self.serverSteps, serverStep, cap: Self.serverCap)
        if begin(.server, delay) {
            serverStep = next(serverStep, Self.serverSteps)
            overloadPause = overload
        } else if overload, running == .server || running == .configuration {
            overloadPause = true
        }
    }

    /// An entry's own retry uses the server ladder and jitter without pausing the queue.
    func serverDelay(step: Int) -> TimeInterval {
        delay(Self.serverSteps, step, cap: Self.serverCap)
    }

    /// Only an event-specific failure is disproved by another event's delivery.
    mutating func endsOnEventDelivery(sentAt: TimeInterval) -> Bool {
        let running = kind()
        guard let startedAt else { return false }
        return (running == .configuration || running == .server) && !overloadPause && sentAt > startedAt
    }

    /// The server asked to wait `seconds` (already clamped). Not a ladder: the wait is exact, and
    /// a running `Retry-After` pause only ever gets longer.
    mutating func retryAfter(_ seconds: TimeInterval) {
        let now = clock()
        settle(now)
        if current == .retryAfter {
            deadline = max(deadline, now + seconds)
            return
        }
        _ = begin(.retryAfter, seconds)
    }

    /// The server refused this setup (401, 403, 404, 407, 3xx): the whole queue waits.
    mutating func configuration() {
        let delay = delay(Self.configurationSteps, configurationStep, cap: Self.configurationCap)
        if begin(.configuration, delay) { configurationStep = next(configurationStep, Self.configurationSteps) }
    }

    /// The network is back (a successful online Gravity request, the network path, the return
    /// to the foreground): ends a network pause and restarts its ladder, nothing else.
    mutating func networkRecovered() {
        networkStep = 0
        if current == .network { endPause() }
    }

    /// A new key, section or route: ends a configuration or network pause and restarts the
    /// network ladder; the configuration ladder keeps its step. Server and `Retry-After` pauses
    /// stay: they are about the server, not this setup.
    mutating func configurationChanged() {
        networkRecovered()
        if current == .configuration { endPause() }
    }

    /// The host flushes the queue: a network, server or configuration pause ends now, and every
    /// ladder keeps its step. A `Retry-After` pause stays, and this returns false (no send).
    mutating func liftForFlush() -> Bool {
        settle(clock())
        if current == .retryAfter { return false }
        endPause()
        return true
    }

    /// The queue was cleared: a network or configuration pause ends and its ladder starts over.
    /// A server or `Retry-After` pause keeps its end and step.
    mutating func liftClientPauses() {
        settle(clock())
        networkStep = 0
        configurationStep = 0
        if current == .network || current == .configuration { endPause() }
    }

    /// A /event was delivered: ends a per-event server or configuration pause and restarts
    /// the ladders. Overload and Retry-After pauses keep their deadline.
    mutating func delivered() {
        settle(clock())
        if current != nil && overloadPause { return }
        if current == .server || current == .configuration { endPause() }
        networkStep = 0
        serverStep = 0
        configurationStep = 0
    }

    /// Ends a pause that is over and caps what is left of one.
    private mutating func settle(_ now: TimeInterval) {
        guard let kind = current else { return }
        let left = deadline - now
        if left <= 0 { endPause(); return }
        let cap = Self.cap(kind)
        if left > cap { deadline = now + cap }
    }

    private mutating func endPause() {
        current = nil
        startedAt = nil
        overloadPause = false
    }

    /// Starts `kind` for `delay` unless a pause that wins is running; returns whether it started.
    private mutating func begin(_ kind: Kind, _ delay: TimeInterval) -> Bool {
        let now = clock()
        settle(now)
        let running = current
        if running == kind { return false }
        let replaceable = running == nil || (running == .network && kind != .network)
        let end = now + delay
        if !replaceable && deadline >= end { return false }
        current = kind
        startedAt = now
        overloadPause = false
        deadline = end
        return true
    }

    private func delay(_ steps: [TimeInterval], _ step: Int, cap: TimeInterval?) -> TimeInterval {
        let base = steps[min(max(0, step), steps.count - 1)]
        let random = jitter()
        let factor = 0.8 + 0.4 * (random.isFinite ? min(max(0, random), 1) : 0.5)
        let delay = (base * factor * 1000).rounded() / 1000
        return cap.map { min(delay, $0) } ?? delay
    }

    private func next(_ step: Int, _ steps: [TimeInterval]) -> Int { min(step + 1, steps.count - 1) }

    private static func cap(_ kind: Kind) -> TimeInterval {
        switch kind {
        case .server: return serverCap
        case .configuration: return configurationCap
        case .network, .retryAfter: return remainingCap
        }
    }
}
