import UIKit

/// Owns an unbound response until its first attachment. Only time with no
/// eligible anchor consumes the budget; FIFO time is paused unconditionally.
@MainActor internal final class TooltipPendingAnchor {
    let id = UUID()
    let selector: String
    private weak var requester: GravityAnchorRegistration?
    private let requesterID: UUID?
    private let valid: () -> Bool
    private let now: () -> TimeInterval
    private let sleep: (UInt64) async throws -> Void
    private let expired: (UUID) -> Void
    private var continuation: CheckedContinuation<GravityAnchorRegistration?, Never>?
    private var observation: UUID?
    private var deadline: Task<Void, Never>?
    private var deadlineVersion: UInt64 = 0
    private var remaining: TimeInterval = 10
    private var waitingSince: TimeInterval?
    private var queued = false
    private var finished = false
    private(set) var didTimeOut = false
    var remainingBudget: TimeInterval { max(0, remaining - (waitingSince.map { max(0, now() - $0) } ?? 0)) }
    var isValid: Bool { !finished && valid() }
    var eligible: GravityAnchorRegistration? {
        guard !finished, !queued else { return nil }
        return GravityAnchorRegistry.deliveryRegistration(selector: selector, requester: requester)
    }

    init(selector: String, requester: GravityAnchorRegistration?, valid: @escaping () -> Bool,
         now: @escaping () -> TimeInterval, sleep: @escaping (UInt64) async throws -> Void,
         expired: @escaping (UUID) -> Void) {
        self.selector = selector; self.requester = requester; requesterID = requester?.id
        self.valid = valid; self.now = now; self.sleep = sleep; self.expired = expired
    }
    func start() {
        GravityAnchorRegistry.beginPendingDelivery(id, selector: selector, requester: requesterID)
        observation = GravityAnchorRegistry.observeEligibility(selector: selector) { [weak self] in self?.sample() }
        sample()
    }
    func setQueued(_ value: Bool) {
        guard !finished else { return }
        if value {
            consumeWaitingTime()
            if remaining <= 0 { finish(timedOut: true); return }
            queued = true; waitingSince = nil; stopDeadline()
        } else { queued = false; sample() }
    }
    func wait() async -> GravityAnchorRegistration? {
        guard !finished else { return nil }
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                guard !self.finished else { continuation.resume(returning: nil); return }
                self.continuation = continuation
                guard !Task.isCancelled else { cancel(); return }
                sample()
            }
        }, onCancel: { Task { @MainActor [weak self] in self?.cancel() } })
    }
    private func consumeWaitingTime() {
        if let waitingSince { remaining = max(0, remaining - max(0, now() - waitingSince)); self.waitingSince = now() }
    }
    private func sample() {
        guard !finished else { return }
        guard valid() else { cancel(); return }
        guard !queued else { return }
        consumeWaitingTime()
        if remaining <= 0 { finish(timedOut: true); return }
        if let anchor = eligible {
            waitingSince = nil; stopDeadline()
            let continuation = continuation; self.continuation = nil
            continuation?.resume(returning: anchor)
        } else {
            if waitingSince == nil { waitingSince = now() }
            if deadline == nil {
                deadlineVersion &+= 1
                let version = deadlineVersion, nanos = UInt64(ceil(remaining * 1_000_000_000))
                deadline = Task { @MainActor [weak self, sleep] in
                    guard !Task.isCancelled else { return }
                    do { try await sleep(nanos) } catch { return }
                    guard !Task.isCancelled, let self, version == self.deadlineVersion else { return }
                    self.deadline = nil; self.sample()
                }
            }
        }
    }
    private func stopDeadline() { deadlineVersion &+= 1; deadline?.cancel(); deadline = nil }
    private func finish(timedOut: Bool = false) {
        guard !finished else { return }
        finished = true; didTimeOut = timedOut
        if let observation { GravityAnchorRegistry.removeEligibilityObserver(observation) }
        observation = nil; stopDeadline()
        GravityAnchorRegistry.endPendingDelivery(id)
        let continuation = continuation; self.continuation = nil
        continuation?.resume(returning: nil)
        if timedOut { expired(id) }
    }
    func release() { finish() }
    func cancel() { finish() }
}
