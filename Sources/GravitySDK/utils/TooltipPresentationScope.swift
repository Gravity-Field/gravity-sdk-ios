import Foundation

/// Retains one campaign reservation while an ordinary tooltip step transfers to
/// another SDK presentation. Independent retained sources share the same scope.
internal final class TooltipPresentationScope {
    private let gate: InAppPresentationGate
    private let contentId: String
    private let valid: () -> Bool
    private let finished: () -> Void
    private var attachments: Set<UUID> = []
    private var transfers = 0
    private var didFinish = false
    var hasOwners: Bool { gate.scoped { !attachments.isEmpty || transfers > 0 } }

    init(gate: InAppPresentationGate, contentId: String, valid: @escaping () -> Bool, finished: @escaping () -> Void = {}) {
        self.gate = gate
        self.contentId = contentId
        self.valid = valid
        self.finished = finished
    }

    func attach(_ id: UUID) {
        gate.scoped {
            attachments.insert(id)
            didFinish = false
            if valid() { gate.attached(contentId: contentId) }
        }
    }

    func detach(_ id: UUID) {
        gate.scoped {
            attachments.remove(id)
            releaseIfFinished()
        }
    }

    func beginTransfer() {
        gate.scoped { transfers += 1 }
    }

    func endTransfer() {
        gate.scoped {
            transfers = max(0, transfers - 1)
            releaseIfFinished()
        }
    }

    private func releaseIfFinished() {
        guard attachments.isEmpty && transfers == 0 else { return }
        if valid() { gate.detached(contentId: contentId) }
        if !didFinish { didFinish = true; finished() }
    }
}

/// Also releases failed UIKit attachment attempts when their owner is disposed.
internal final class TooltipPresentationAttachment {
    private let scope: TooltipPresentationScope
    private let id = UUID()
    private let lock = NSLock()
    private var finished = false

    init(_ scope: TooltipPresentationScope) {
        self.scope = scope
        scope.attach(id)
    }

    func finish() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        lock.unlock()
        scope.detach(id)
    }

    deinit { finish() }
}
