import UIKit

/// A registration owns only weak references to host UI. A fetch can retain its token
/// without retaining a window or preventing host disposal.
@MainActor internal final class GravityAnchorRegistration {
    let id = UUID()
    let selector: String
    weak var view: GravityAnchorView?
    var pageContext: PageContext? { view?.anchorPageContext }
    var isReady = false
    var hasFetched = false
    private var fetchCount = 0
    private var automaticFetchInFlight = false
    var inFlight: Bool { fetchCount > 0 || automaticFetchInFlight }
    func beginFetch() {
        fetchCount += 1
        requestStarted()
    }
    func endFetch() {
        fetchCount = max(0, fetchCount - 1)
        hasFetched = !waitingForUnlock
        if waitingForUnlock { scheduleIfNeeded() }
    }
    var isDisposed = false
    private var scheduled = false
    private var identityVersion: UInt64
    private var observation: TooltipLayoutObservation?
    private var changed: [UUID: () -> Void] = [:]
    private var screenWasAway = false
    private var returnedAfterSilentClose = false
    private var observedTransition: ObjectIdentifier?
    private var waitingForUnlock = false
    private var deferredContext: PageContext?
    private var hasRequested = false
    private var candidateOnly = false
    var canStartRequest: Bool { !candidateOnly }
    func markCandidateOnlyIfFresh() {
        guard !hasRequested, !inFlight, !hasOpenTooltip else { return }
        candidateOnly = true; hasRequested = true; hasFetched = true
        waitingForUnlock = false; deferredContext = nil
    }
    private var closedSilently = false
    private var identityEndedPresentation = false
    var wasClosedSilently: Bool { closedSilently }
    private var userClosed = false
    var wasUserClosed: Bool { userClosed }
    var tooltipOwner: UUID?
    var hasOpenTooltip: Bool { tooltipOwner != nil }
    var isEligibleForDelivery: Bool { !userClosed && windowRect != nil }
    func receivedTooltip() { hasRequested = true; hasFetched = true; closedSilently = false }
    private var canAutomaticallyRequest: Bool {
        !candidateOnly && !userClosed && (!hasRequested || (closedSilently && returnedAfterSilentClose))
    }
    func ended(silently: Bool) {
        closedSilently = silently
        if !silently { userClosed = true }
        else { GravityAnchorRegistry.selectorEndedSilently(selector) }
        GravityAnchorRegistry.eligibilityChanged(selector)
    }
    func selectorEndedSilently() {
        if candidateOnly { closedSilently = true }
    }
    func presentationInvalidatedForIdentity() {
        identityEndedPresentation = true
    }

    func deferUntilUnlock(pageContext: PageContext? = nil) {
        waitingForUnlock = true
        isReady = true
        hasFetched = false
        if let pageContext { deferredContext = pageContext }
    }
    func unlockPresentation() {
        if waitingForUnlock { scheduleIfNeeded() }
    }
    func requestStarted() {
        hasRequested = true
        closedSilently = false
        waitingForUnlock = false
        deferredContext = nil
    }

    func observeChanges(_ callback: @escaping () -> Void) -> UUID {
        let token = UUID(); changed[token] = callback; return token
    }
    func removeObserver(_ token: UUID) { changed.removeValue(forKey: token) }
    func layoutChanged() {
        if let coordinator = controller?.transitionCoordinator, coordinator.isAnimated {
            let id = ObjectIdentifier(coordinator as AnyObject)
            if observedTransition != id {
                observedTransition = id
                let registered = coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.layoutChanged()
                        self?.observedTransition = nil
                    }
                }
                if !registered { observedTransition = nil }
            }
        }
        if !isCurrent { screenWasAway = true }
        if screenWasAway && isCurrent {
            screenWasAway = false
            returnedAfterSilentClose = true
        }
        if closedSilently, returnedAfterSilentClose,
           visibleFraction(clippingTo: visibleArea) >= 0.5 {
            hasFetched = false; candidateOnly = false
        }
        Array(changed.values).forEach { $0() }
        GravityAnchorRegistry.eligibilityChanged(selector)
        scheduleIfNeeded()
    }
    var visibleArea: CGRect? {
        guard let window = view?.window else { return nil }
        var safe = window.bounds.inset(by: window.safeAreaInsets)
        if let hostView = controller?.viewIfLoaded {
            let hostSafe = hostView.convert(hostView.safeAreaLayoutGuide.layoutFrame, to: window)
            if !hostSafe.isEmpty { safe = safe.intersection(hostSafe) }
        }
        let keyboard = TooltipKeyboardState.shared.frame
        return TooltipKeyboardState.safeRectangle(safe,
            observed: keyboard.isNull ? nil : window.convert(keyboard, from: window.screen.coordinateSpace),
            native: nil, requiresKnownFrame: false)
    }

    init(selector: String, view: GravityAnchorView) {
        self.selector = selector
        self.view = view
        identityVersion = GravityAnchorRegistry.identityVersion
        if GravityAnchorRegistry.selectorBusy(selector, except: self) { markCandidateOnlyIfFresh() }
    }

    var controller: UIViewController? { view?.findPresentingViewController() }
    var isCurrent: Bool {
        guard !isDisposed, let view, view.window != nil, let controller,
              !controller.isBeingDismissed, !controller.isMovingFromParent,
              controller.viewIfLoaded?.window === view.window else { return false }
        // A navigation/tab child is current only when every owning container
        // selects it. Covers in the same window also invalidate the host.
        var child: UIViewController = controller
        while let parent = child.parent {
            if let navigation = parent as? UINavigationController, navigation.visibleViewController !== child { return false }
            if let tabs = parent as? UITabBarController, tabs.selectedViewController !== child { return false }
            if parent.presentedViewController != nil { return false }
            child = parent
        }
        return controller.presentedViewController == nil && child.presentedViewController == nil
    }
    var windowRect: CGRect? {
        guard visibleFraction(clippingTo: visibleArea) >= 0.5 else { return nil }
        return visibleWindowRect(clippingTo: visibleArea)
    }

    func visibleWindowRect(clippingTo safe: CGRect?) -> CGRect? {
        guard isCurrent, let view, let window = view.window else { return nil }
        var clipped = view.convert(view.bounds, to: window).intersection(safe ?? window.bounds)
        var ancestor: UIView? = view
        while let item = ancestor {
            guard !item.isHidden, item.alpha > 0.01 else { return nil }
            if item.clipsToBounds { clipped = clipped.intersection(item.convert(item.bounds, to: window)) }
            ancestor = item.superview
        }
        return clipped.isNull || clipped.isEmpty ? nil : clipped
    }

    /// Window and ancestor clipping determine eligibility; clear wrapper backgrounds
    /// remain valid because the host content, rather than the wrapper, is visible.
    func visibleFraction(clippingTo safe: CGRect? = nil) -> CGFloat {
        guard isCurrent, let view, let window = view.window else { return 0 }
        return visibleFraction(of: view.convert(view.bounds, to: window), in: window, clippingTo: safe)
    }

    private func visibleFraction(of rect: CGRect, in window: UIWindow, clippingTo safe: CGRect?) -> CGFloat {
        guard let view, rect.width > 0, rect.height > 0 else { return 0 }
        var clipped = rect.intersection(window.bounds)
        if let safe { clipped = clipped.intersection(safe) }
        var current: UIView? = view
        while let ancestor = current {
            guard !ancestor.isHidden, ancestor.alpha > 0.01 else { return 0 }
            if ancestor.clipsToBounds {
                clipped = clipped.intersection(ancestor.convert(ancestor.bounds, to: window))
            }
            current = ancestor.superview
        }
        guard !clipped.isNull, !clipped.isEmpty else { return 0 }
        return min(1, clipped.width * clipped.height / (rect.width * rect.height))
    }

    func onReady() {
        guard !isDisposed else { return }
        // A callback retained by a permanently unmounted SwiftUI host is inert.
        // First readiness may precede its first insertion in the hierarchy.
        guard view?.window != nil || view?.hasMounted == false else { return }
        isReady = true
        scheduleIfNeeded()
    }

    func mounted() {
        guard !isDisposed else { return }
        if identityVersion != GravityAnchorRegistry.identityVersion { identityChanged() }
        if GravityAnchorRegistry.selectorBusy(selector, except: self) { markCandidateOnlyIfFresh() }
        GravityAnchorRegistry.register(self)
        if closedSilently {
            returnedAfterSilentClose = true; hasFetched = false; isReady = true; candidateOnly = false
        }
        if let view {
            observation = TooltipLayoutObservation(view: view) { [weak self] in self?.layoutChanged() }
        }
        layoutChanged()
        scheduleIfNeeded()
    }

    func identityChanged() {
        identityVersion = GravityAnchorRegistry.identityVersion
        let endedPresentation = identityEndedPresentation
        identityEndedPresentation = false
        userClosed = false; candidateOnly = false
        // Replace old identity suppression with a fresh D8 silent-end marker.
        // Visibility/readiness alone cannot re-request it before screen return.
        closedSilently = endedPresentation
        hasFetched = endedPresentation; hasRequested = endedPresentation
        if endedPresentation {
            returnedAfterSilentClose = false
            screenWasAway = !isCurrent
            isReady = true
        } else if !inFlight { scheduleIfNeeded() }
    }

    func scheduleIfNeeded() {
        guard isReady, !hasFetched, !inFlight, !scheduled,
              GravityAnchorRegistry.owns(self), isCurrent,
              windowRect != nil else { return }
        guard canStartRequest else { return }
        if GravityAnchorRegistry.selectorBusy(selector, except: self) { markCandidateOnlyIfFresh(); return }
        if GravitySDK.instance.presentationIsLocked { deferUntilUnlock(); return }
        guard waitingForUnlock || canAutomaticallyRequest else { return }
        scheduled = true
        // Readiness is processed on the next UI turn, after the host has had a
        // layout opportunity. Force any pending layout before resolving its rect.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduled = false
            guard !self.isDisposed, self.isReady, !self.hasFetched, !self.inFlight,
                  GravityAnchorRegistry.owns(self), self.isCurrent,
                  self.windowRect != nil,
                  self.canStartRequest,
                  self.waitingForUnlock || self.canAutomaticallyRequest,
                  let view = self.view, let controller = self.controller else { return }
            if GravityAnchorRegistry.selectorBusy(self.selector, except: self) { self.markCandidateOnlyIfFresh(); return }
            if GravitySDK.instance.presentationIsLocked { self.deferUntilUnlock(); return }
            view.window?.layoutIfNeeded()
            let pageContext = self.deferredContext ?? self.pageContext
            self.hasFetched = true
            self.requestStarted()
            self.automaticFetchInFlight = true
            let sdk = GravitySDK.instance
            let host = WeakAnchorHost(controller)
            Task { @MainActor [weak self] in
                guard let self else { return }
                await sdk.fetchAnchorContent(selector: self.selector, pageContext: pageContext, host: host, requestingAnchor: self)
                self.automaticFetchInFlight = false
                if GravitySDK.instance !== sdk {
                    self.hasFetched = false
                    self.scheduleIfNeeded()
                } else {
                    self.hasFetched = !self.waitingForUnlock
                    if self.waitingForUnlock { self.scheduleIfNeeded() }
                }
            }
        }
    }

    func dispose() {
        guard !isDisposed else { return }
        isDisposed = true
        GravityAnchorRegistry.unregister(self)
        observation = nil
        Array(changed.values).forEach { $0() }
        view = nil
    }
}

@MainActor internal final class GravityAnchorRegistry {
    static let shared = GravityAnchorRegistry()
    private init() {}
    func registration(selector: String) -> GravityAnchorRegistration? { Self.registration(selector: selector) }
    func isCurrent(_ registration: GravityAnchorRegistration) -> Bool { Self.owns(registration) && registration.isCurrent }
    func owns(_ registration: GravityAnchorRegistration) -> Bool { Self.owns(registration) }
    private(set) static var identityVersion: UInt64 = 0
    private static var registrations: [String: [GravityAnchorRegistration]] = [:]
    private static var pendingDeliveries: [UUID: (selector: String, requester: UUID?)] = [:]
    private static var eligibilityObservers: [UUID: (String, () -> Void)] = [:]
    static func beginPendingDelivery(_ id: UUID, selector: String, requester: UUID?) { pendingDeliveries[id] = (selector, requester) }
    static func endPendingDelivery(_ id: UUID) { pendingDeliveries.removeValue(forKey: id) }
    static func observeEligibility(selector: String, _ callback: @escaping () -> Void) -> UUID {
        let id = UUID(); eligibilityObservers[id] = (selector, callback); return id
    }
    static func removeEligibilityObserver(_ id: UUID) { eligibilityObservers.removeValue(forKey: id) }
    static func eligibilityChanged(_ selector: String) {
        Array(eligibilityObservers.values).filter { $0.0 == selector }.forEach { $0.1() }
    }
    static func selectorBusy(_ selector: String, except registration: GravityAnchorRegistration?) -> Bool {
        if pendingDeliveries.values.contains(where: {
            $0.selector == selector && (registration == nil || $0.requester != registration?.id)
        }) { return true }
        return registrations[selector]?.contains {
            $0 !== registration && !$0.isDisposed && ($0.inFlight || $0.hasOpenTooltip)
        } == true
    }

    static func register(_ registration: GravityAnchorRegistration) {
        registrations = registrations.mapValues { $0.filter { $0.view != nil && !$0.isDisposed } }
        if registrations[registration.selector]?.contains(where: { $0 === registration }) != true {
            registrations[registration.selector, default: []].append(registration)
        }
        eligibilityChanged(registration.selector)
    }

    static func registration(selector: String) -> GravityAnchorRegistration? {
        registrations[selector] = registrations[selector]?.filter { $0.view != nil && !$0.isDisposed }
        return registrations[selector]?.first { $0.isEligibleForDelivery }
    }
    static func deliveryRegistration(selector: String, requester: GravityAnchorRegistration?) -> GravityAnchorRegistration? {
        if let requester, owns(requester), requester.isEligibleForDelivery { return requester }
        return registration(selector: selector)
    }
    static func registeredAnchor(selector: String) -> GravityAnchorRegistration? {
        registration(selector: selector) ?? registrations[selector]?.first { $0.view != nil && !$0.isDisposed }
    }
    nonisolated static func presentationUnlocked() {
        let notify: @MainActor () -> Void = {
            registrations.values.flatMap { $0 }.forEach { $0.unlockPresentation() }
        }
        if Thread.isMainThread { MainActor.assumeIsolated { notify() } }
        else { DispatchQueue.main.async { notify() } }
    }

    static func owns(_ registration: GravityAnchorRegistration) -> Bool {
        registrations[registration.selector]?.contains(where: { $0.id == registration.id }) == true && !registration.isDisposed
    }

    static func unregister(_ registration: GravityAnchorRegistration) {
        registrations[registration.selector]?.removeAll { $0 === registration }
        eligibilityChanged(registration.selector)
    }
    static func selectorEndedSilently(_ selector: String) {
        registrations[selector]?.forEach { $0.selectorEndedSilently() }
    }

    /// Identity setters are synchronous and may be called off the UI thread.
    /// Actual UI teardown/refetch is serialized on the main thread.
    nonisolated static func identityChanged() {
        let notify: @MainActor () -> Void = {
            identityVersion &+= 1
            pendingDeliveries.removeAll()
            let current = registrations.values.flatMap { $0 }
            current.forEach { $0.identityChanged() }
        }
        if Thread.isMainThread { MainActor.assumeIsolated { notify() } }
        else { DispatchQueue.main.async { notify() } }
    }
}
