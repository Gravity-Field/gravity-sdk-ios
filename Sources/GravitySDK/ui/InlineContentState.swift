import Foundation
import Combine
import SwiftUI
import UIKit

/// Tracks removal from the window even when a UIKit host is retained for reuse.
internal struct InlinePlacementLifecycle: UIViewRepresentable {
    let onMount: () -> Void
    let onUnmount: () -> Void

    func makeUIView(context: Context) -> LifecycleView {
        let view = LifecycleView()
        view.onMount = onMount
        view.onUnmount = onUnmount
        return view
    }

    func updateUIView(_ view: LifecycleView, context: Context) {
        view.onMount = onMount
        view.onUnmount = onUnmount
    }

    final class LifecycleView: UIView {
        var onMount: (() -> Void)?
        var onUnmount: (() -> Void)?
        private var mounted = false
        private var notifiedMount = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let mounted = window != nil
            guard self.mounted != mounted else { return }
            self.mounted = mounted
            if mounted {
                // Starting a load publishes state; let SwiftUI finish mounting first.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.mounted, !self.notifiedMount else { return }
                    self.notifiedMount = true
                    self.onMount?()
                }
            } else {
                notifiedMount = false
                onUnmount?()
            }
        }
    }
}

/// Shared lifecycle for every inline placement. Stale loads retry for the current
/// identity; completed content is cached only within its identity generation. Access on the main thread.
internal final class InlineContentState<Value>: ObservableObject {
    struct Load: Equatable {
        let generation: UInt64
        fileprivate let owner: UInt64
        fileprivate let id = UUID()
    }

    @Published private(set) var value: Value?
    @Published private(set) var isLoading = true
    @Published private(set) var height: CGFloat?
    @Published private(set) var openingID: UUID?
    private(set) var pageContext: PageContext?

    private let sessions: SessionManager
    let reloadRequested = PassthroughSubject<Void, Never>()
    private var identityObserver: AnyCancellable?
    private var completedGeneration: UInt64?
    private var active: Load?
    private var pendingTask: Task<Void, Never>?
    private var isMounted = false
    private var completed = false
    private var visibleOpeningID: UUID?
    private var impressedOpeningID: UUID?

    init(sessions: SessionManager = GravitySDK.instance.inlineSessions) {
        self.sessions = sessions
        identityObserver = NotificationCenter.default.publisher(for: SessionManager.contentIdentityDidChange, object: sessions)
            .sink { [weak self] _ in
                guard let self else { return }
                let staleActive = self.active.map { !self.sessions.isCurrent($0.generation) } ?? false
                let staleCompleted = self.invalidateCompletedIdentity()
                guard staleActive || staleCompleted else { return }
                if staleActive { self.dropStaleActive() }
                guard self.isMounted else { return }
                self.isLoading = true
                self.reloadRequested.send()
            }
    }

    func appear() {
        isMounted = true
        invalidateCompletedIdentity()
    }

    /// The placement keeps its height until the new answer: a zero one would hide the loader
    /// of the host and update its table while the host is changing it.
    @discardableResult private func invalidateCompletedIdentity() -> Bool {
        guard let completedGeneration, !sessions.isIdentityCurrent(completedGeneration) else { return false }
        clearContent()
        return true
    }

    func disappear() {
        isMounted = false
    }

    /// Changed context invalidates rendered content and any pending answer.
    func pageContextChanged() { clear() }

    func begin() -> Load? {
        invalidateCompletedIdentity()
        guard isMounted, !completed else { return nil }
        if let active, sessions.isCurrent(active.generation) { return nil }
        dropStaleActive()
        let snapshot = sessions.contentSnapshot()
        let load = Load(generation: snapshot.generation, owner: snapshot.owner)
        active = load
        isLoading = true
        return load
    }

    func attach(_ task: Task<Void, Never>, to load: Load) {
        guard active == load else { task.cancel(); return }
        pendingTask = task
    }

    /// Returns true when the caller must retry its load for the current identity.
    @discardableResult
    func complete(_ load: Load, value: Value?, height: CGFloat?, pageContext: PageContext? = nil) -> Bool {
        guard active == load else { return false }
        active = nil
        pendingTask = nil
        guard sessions.isCurrent(load.generation) else {
            return isMounted
        }
        completed = true
        completedGeneration = load.owner
        openingID = load.id
        self.pageContext = pageContext
        self.value = value
        self.height = height
        isLoading = false
        return false
    }

    /// Appearance belongs to the load, even when its rendered view is recreated.
    func markImpressed(openingID: UUID?) -> Bool {
        guard let openingID, isCurrent(openingID: openingID), value != nil,
              impressedOpeningID != openingID else { return false }
        impressedOpeningID = openingID
        return true
    }

    /// Loaded state owns visibility, even if its rendered tracker is recreated.
    func markVisible(openingID: UUID?) -> Bool {
        guard let openingID, isCurrent(openingID: openingID), value != nil,
              visibleOpeningID != openingID else { return false }
        visibleOpeningID = openingID
        return true
    }

    func isCurrent(openingID: UUID?) -> Bool {
        guard completed, let completedGeneration, sessions.isIdentityCurrent(completedGeneration) else { return false }
        return openingID != nil && self.openingID == openingID
    }

    func isCurrent(_ load: Load) -> Bool { isCurrent(openingID: load.id) }

    private func cancelActive() {
        pendingTask?.cancel()
        detachActive()
    }

    private func detachActive() {
        active = nil
        pendingTask = nil
    }

    /// The first anonymous answer still names the device after a sign-in: only its content is dropped.
    private func dropStaleActive() {
        if sessions.isOpeningDevice { detachActive() } else { cancelActive() }
    }

    func clear() {
        clearContent()
        height = 0
    }

    private func clearContent() {
        completed = false
        completedGeneration = nil
        openingID = nil
        cancelActive()
        value = nil
        pageContext = nil
        isLoading = false
    }
}
