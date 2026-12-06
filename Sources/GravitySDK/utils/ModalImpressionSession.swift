import Foundation

/// One logical opening, shared by frame detection, explicit close, and OPEN_STEP.
internal final class ModalImpressionSession {
    private let lock = NSRecursiveLock()
    private var appeared = false
    private var fired = false
    private var protected = false
    private var transferCount = 0
    func beginTransfer() { lock.lock(); transferCount += 1; lock.unlock() }
    func endTransfer() { lock.lock(); transferCount = max(0, transferCount - 1); lock.unlock() }
    // True means accepted by the SDK outbox; its staged protection survives UI disposal.
    private let confirm: () -> Bool
    private let release: () -> Void
    private let valid: () -> Bool
    var isValid: Bool { valid() }

    init(confirm: @escaping () -> Bool, release: @escaping () -> Void, valid: @escaping () -> Bool = { true }) {
        self.confirm = confirm
        self.release = release
        self.valid = valid
    }

    var hasFired: Bool {
        lock.lock(); defer { lock.unlock() }
        return fired
    }

    func confirmFrame(isActive: Bool) {
        lock.lock(); defer { lock.unlock() }
        guard isActive, isValid else { return }
        appeared = true
        fireIfNeeded()
    }

    func explicitClose() {
        lock.lock(); defer { lock.unlock() }
        guard appeared else { return }
        fireIfNeeded()
    }

    func disappeared() {
        lock.lock(); defer { lock.unlock() }
        appeared = false
        if !protected && transferCount == 0 { release() }
    }

    private func fireIfNeeded() {
        guard !fired else { return }
        // Set before invoking callbacks, which may synchronously dismiss the UI.
        fired = true
        protected = confirm()
    }
}
