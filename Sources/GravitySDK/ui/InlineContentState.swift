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
/// identity; already rendered content stays until a normal reload. Access on the main thread.
internal final class InlineContentState<Value>: ObservableObject {
    struct Load: Equatable {
        fileprivate let generation: UInt64
        fileprivate let id = UUID()
    }

    @Published private(set) var value: Value?
    @Published private(set) var isLoading = true
    @Published private(set) var height: CGFloat?
    @Published private(set) var openingID: UUID?
    private(set) var pageContext: PageContext?

    private let sessions: SessionManager
    private var active: Load?
    private var pendingTask: Task<Void, Never>?
    private var isMounted = false
    private var completed = false
    private var visibleOpeningID: UUID?
    private var impressedOpeningID: UUID?

    init(sessions: SessionManager = GravityRepository.instance.sessionManager) {
        self.sessions = sessions
    }

    func appear() { isMounted = true }

    func disappear() {
        isMounted = false
    }

    /// Changed context invalidates rendered content and any pending answer.
    func pageContextChanged() { clear() }

    func begin() -> Load? {
        guard isMounted, !completed else { return nil }
        if let active, sessions.isCurrent(active.generation) { return nil }
        pendingTask?.cancel()
        pendingTask = nil
        let load = Load(generation: sessions.generation)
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
        openingID = load.id
        self.pageContext = pageContext
        self.value = value
        self.height = height
        isLoading = false
        return false
    }

    /// Appearance belongs to the load, even when its rendered view is recreated.
    func markImpressed(openingID: UUID?) -> Bool {
        guard let openingID, completed, value != nil, self.openingID == openingID,
              impressedOpeningID != openingID else { return false }
        impressedOpeningID = openingID
        return true
    }

    /// Loaded state owns visibility, even if its rendered tracker is recreated.
    func markVisible(openingID: UUID?) -> Bool {
        guard let openingID, completed, value != nil, self.openingID == openingID,
              visibleOpeningID != openingID else { return false }
        visibleOpeningID = openingID
        return true
    }

    func clear() {
        completed = false
        active = nil
        pendingTask?.cancel()
        pendingTask = nil
        value = nil
        pageContext = nil
        height = 0
        isLoading = false
    }
}
