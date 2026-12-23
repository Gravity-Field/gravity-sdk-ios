import Foundation
import CryptoKit
import SwiftUI
import UIKit

public typealias ProductFilter = (Slot) -> Bool
public typealias GravityEventCallback = (TrackingEvent) -> Void
/// Receives the content of a campaign the app renders itself (headless mode).
public typealias GravityContentCallback = (GravityDataResponse<ContentResponse>) -> Void
public typealias GravityLogListener = @Sendable (LogLevel, String) -> Void


public class GravitySDK {
    internal let chooseInstanceID = UUID()
    internal let apiKey: String
    internal let section: String
    private let gravityEventCallback: GravityEventCallback?
    private let gravityContentCallback: GravityContentCallback?
    internal let productViewBuilder: ProductViewBuilder?
    internal let productFilter: ProductFilter?
    internal let customFont: UIFont?
    private let inAppPreparation: InAppPreparation?
    private let presentationTiming: PresentationTiming
    private let presentationRevision = PresentationRevision()
    private let inAppPresentations = InAppPresentationRegistry()
    private let formOpenings = FormOpeningRegistry()
    private let formEventSchedule: (@escaping () async -> Void) -> Void
    private var tooltip: GravityTooltipPresentation?
    private var activeTooltipScope: TooltipPresentationScope?
    @MainActor private final class PendingTooltip {
        let content: CampaignContent
        let campaign: Campaign
        let pageContext: PageContext
        let generation: UInt64
        let binding: TooltipPendingAnchor
        let reservation: InAppPresentationGate.Reservation
        let contentIds: [String]
        var preparationCompleted = false
        var prepared: CampaignContent?
        init(content: CampaignContent, campaign: Campaign, pageContext: PageContext, generation: UInt64,
             binding: TooltipPendingAnchor, reservation: InAppPresentationGate.Reservation, contentIds: [String]) {
            self.content = content; self.campaign = campaign; self.pageContext = pageContext; self.generation = generation
            self.binding = binding; self.reservation = reservation; self.contentIds = contentIds
        }
    }
    private var pendingTooltips: [PendingTooltip] = []
    private var pendingTooltipAnchors: [UUID: TooltipPendingAnchor] = [:]
    private var drainingTooltips = false
    internal let tooltipKeyboardState = TooltipKeyboardState.shared
    @MainActor internal var tooltipEnvironment: TooltipEnvironment?
    @MainActor internal var currentPresentationRevision: UInt64 { presentationRevision.current }
    @MainActor internal var currentTooltip: GravityTooltipPresentation? { tooltip }
    @MainActor internal var queuedTooltipContents: [String] { pendingTooltips.map { $0.content.contentId } }
    @MainActor internal var pendingTooltipBudget: TimeInterval? { pendingTooltipAnchors.values.first?.remainingBudget }
    internal var campaignDelayTiming = CampaignDelayTiming()
    internal var windowActivity: @MainActor (UIWindow) -> (app: Bool, scene: Bool) = ModalFrameProbe.currentActivity
    private let offlineEventQueueLock = NSLock()
    private var _offlineEventQueue: OfflineEventQueue?
    /// The `/event` queue of this API key and section, opened on first use. The SDK before
    /// `initialize` never opens one.
    internal var offlineEventQueue: OfflineEventQueue {
        get {
            offlineEventQueueLock.lock()
            defer { offlineEventQueueLock.unlock() }
            if let queue = _offlineEventQueue { return queue }
            let queue = EventQueueRegistry.queue(apiKey: apiKey, section: section)
            _offlineEventQueue = queue
            return queue
        }
        set {
            offlineEventQueueLock.lock()
            _offlineEventQueue = newValue
            offlineEventQueueLock.unlock()
        }
    }
    /// Tests: this instance has opened its queue.
    internal var hasOfflineEventQueueForTests: Bool {
        offlineEventQueueLock.lock()
        defer { offlineEventQueueLock.unlock() }
        return _offlineEventQueue != nil
    }
    /// The SDK before `initialize` (`GravitySDK.instance` then): it has no queue of its own.
    private var isUninitializedPlaceholder = false
    /// The identity lifetime of queued events: the queue's, or the shared one before `initialize`.
    internal var eventIdentityLifetime: EventIdentityLifetime {
        isUninitializedPlaceholder ? EventQueueRegistry.sharedIdentityLifetime() : offlineEventQueue.identityLifetime
    }

    internal init(
        apiKey: String,
        section: String,
        gravityEventCallback: GravityEventCallback?,
        gravityContentCallback: GravityContentCallback? = nil,
        productViewBuilder: ProductViewBuilder?,
        productFilter: ProductFilter?,
        uiSettings: UISettings?,
        inAppPreparation: InAppPreparation? = nil,
        visibleImpressionStore: VisibleImpressionStore? = nil,
        presentationTiming: PresentationTiming = PresentationTiming(),
        repository: GravityRepository = .instance,
        formEventSchedule: @escaping (@escaping () async -> Void) -> Void = { work in Task { await work() } }
    ) {
        self.formEventSchedule = formEventSchedule
        self.presentationTiming = presentationTiming
        self.repository = repository
        self.apiKey = apiKey
        self.section = section
        let store = visibleImpressionStore ?? Self.impressionStore(apiKey: apiKey, section: section)
        let gate = InAppPresentationGate()
        self.presentationGate = gate
        self.visibleImpressionDelivery = VisibleImpressionDelivery(
            send: { try await GravityRepository.instance.trackVisibleImpressionAttempt(url: $0, apiKey: apiKey) },
            retryable: EngagementTransport.isRetryable,
            store: store,
            startsSuspended: true,
            discarded: { [weak gate] entry in
                gate?.discardDelivery(scope: entry.scope, campaignId: entry.campaignId, contentId: entry.contentId)
            },
            acknowledged: { [weak gate] entry in
                gate?.acknowledgeDelivery(scope: entry.scope, campaignId: entry.campaignId, contentId: entry.contentId)
            }
        )
        self.gravityEventCallback = gravityEventCallback
        self.gravityContentCallback = gravityContentCallback
        self.productViewBuilder = productViewBuilder
        self.productFilter = productFilter
        self.inAppPreparation = inAppPreparation

        if let fontName = uiSettings?.fontName {
            let font = UIFont(name: fontName, size: UIFont.labelFontSize)
            if font == nil {
                GravityLogger.e(
                    Self.TAG,
                    "Failed to load font '\(fontName)', using system font"
                )
            }
            self.customFont = font
        } else {
            self.customFont = nil
        }
        gate.deliveryPending = { [weak self] campaignId in
            guard let self else { return false }
            return store.protects(scope: self.impressionScope, campaignId: campaignId)
        }
        gate.deliveryScope = { [weak self] in self?.impressionScope ?? "" }
        store.observeInsert { [weak delivery = visibleImpressionDelivery] in
            Task { await delivery?.resumePending() }
        }
    }

    private static var _instance: GravitySDK?
    private static var deliveryTransition: Task<Void, Never>?

    private static let uninitializedInstance: GravitySDK = {
        GravityLogger.configure(.error)
        return makeUninitializedPlaceholder()
    }()

    /// An SDK like the one `GravitySDK.instance` returns before `initialize`.
    internal static func makeUninitializedPlaceholder() -> GravitySDK {
        let sdk = GravitySDK(
            apiKey: "",
            section: "",
            gravityEventCallback: nil,
            productViewBuilder: nil,
            productFilter: nil,
            uiSettings: nil
        )
        sdk.isUninitializedPlaceholder = true
        return sdk
    }

    public static var isInitialized: Bool { _instance != nil }

    public static var instance: GravitySDK {
        _instance ?? uninitializedInstance
    }

    private static let TAG = "SDK"

    public static func initialize(
        apiKey: String,
        section: String,
        gravityEventCallback: GravityEventCallback? = nil,
        productViewBuilder: ProductViewBuilder? = nil,
        productFilter: ProductFilter? = nil,
        uiSettings: UISettings? = nil,
        logLevel: LogLevel = .error
    ) {
        initialize(apiKey: apiKey, section: section, gravityEventCallback: gravityEventCallback,
                   productViewBuilder: productViewBuilder, productFilter: productFilter,
                   uiSettings: uiSettings, logLevel: logLevel, inAppPreparation: nil)
    }

    public static func initialize(
        apiKey: String,
        section: String,
        gravityEventCallback: GravityEventCallback? = nil,
        productViewBuilder: ProductViewBuilder? = nil,
        productFilter: ProductFilter? = nil,
        uiSettings: UISettings? = nil,
        logLevel: LogLevel = .error,
        inAppPreparation: InAppPreparation?
    ) {
        GravityLogger.configure(logLevel)
        let next = GravitySDK(
            apiKey: apiKey,
            section: section,
            gravityEventCallback: gravityEventCallback,
            productViewBuilder: productViewBuilder,
            productFilter: productFilter,
            uiSettings: uiSettings,
            inAppPreparation: inAppPreparation
        )
        initialize(next, logLevel: logLevel)
    }

    /// - Parameter gravityContentCallback: Called on the main thread with the same response that
    ///   `trackViewNoShow`, `triggerEventNoShow`, `getContentBySelectorWithDetails` and
    ///   `getContentByCampaignIdWithDetails` return.
    public static func initialize(
        apiKey: String,
        section: String,
        gravityEventCallback: GravityEventCallback? = nil,
        gravityContentCallback: GravityContentCallback?,
        productViewBuilder: ProductViewBuilder? = nil,
        productFilter: ProductFilter? = nil,
        uiSettings: UISettings? = nil,
        logLevel: LogLevel = .error,
        inAppPreparation: InAppPreparation? = nil
    ) {
        GravityLogger.configure(logLevel)
        let next = GravitySDK(
            apiKey: apiKey,
            section: section,
            gravityEventCallback: gravityEventCallback,
            gravityContentCallback: gravityContentCallback,
            productViewBuilder: productViewBuilder,
            productFilter: productFilter,
            uiSettings: uiSettings,
            inAppPreparation: inAppPreparation
        )
        initialize(next, logLevel: logLevel)
    }

    internal static func initialize(_ next: GravitySDK, logLevel: LogLevel = .error) {
        GravityLogger.configure(logLevel)
        let previous = _instance
        let nextEventQueue = next.offlineEventQueue
        // A new key or section may be what the server was waiting for, and the entries of a key
        // that came back are due again. The same ones again change nothing for the server: a
        // pause keeps its time and step, and the queue is only woken (by start).
        let configurationChanged = previous.map { $0.apiKey != next.apiKey || $0.section != next.section } ?? false
        if configurationChanged { nextEventQueue.markConfigurationChange() }
        previous?.presentationGate.scoped {
            previous?.presentationGate.reset()
            // Reject old choose configurations before session invalidation wakes waiters.
            previous?.repository.invalidateChooseInstance(nextInstanceID: next.chooseInstanceID)
            previous?.repository.sessionManager.invalidateInstance(
                identityChanged: configurationChanged || previous?.repository !== next.repository, previousUser: previous?._user?.custom)
            previous?.formOpenings.invalidateForms()
            previous?.invalidateTooltip()
        }
        if previous?.repository !== next.repository { next.repository.invalidateChooseInstance(nextInstanceID: next.chooseInstanceID) }
        _instance = next
        // A concurrent setOptions now either targets next or is visible in this snapshot.
        let config = SdkConfiguration.shared.snapshot
        _ = nextEventQueue.routeChanged(config.proxyUrl)
        GravityAnchorRegistry.identityChanged()
        let predecessor = deliveryTransition
        deliveryTransition = Task {
            // Serialize rapid A → B → C reinitializations, even before B has started.
            await predecessor?.value
            if let previous, previous.offlineEventQueue !== nextEventQueue {
                await previous.offlineEventQueue.stop()
            }
            if let previous { await previous.visibleImpressionDelivery.stop() }
            await next.visibleImpressionDelivery.start()
            if configurationChanged { await nextEventQueue.configurationMarked() }
            // The application state is read on the main thread after the queue's observers are
            // added (S17), so a lifecycle notification posted meanwhile wins over a stale read.
            // A launch in the background (a push, a background fetch) starts the queue there;
            // no `UIApplication` (an app extension) reads as the foreground.
            await nextEventQueue.start(initialForeground: {
                if let forced = initialForegroundForTests { return forced }
                return await MainActor.run { UIApplication.shared.applicationState != .background }
            })
        }
    }

    /// Tests: the application state the queue starts in, instead of `applicationState`.
    static var initialForegroundForTests: Bool?

    static func waitForDeliveryTransitionForTests() async { await deliveryTransition?.value }

    private static let impressionStoreLock = NSLock()
    private static var impressionStores: [String: VisibleImpressionStore] = [:]

    private static func impressionStore(apiKey: String, section: String) -> VisibleImpressionStore {
        impressionStoreLock.lock(); defer { impressionStoreLock.unlock() }
        let namespace = SHA256.hash(data: Data((apiKey + "\n" + section).utf8))
            .map { String(format: "%02x", $0) }.joined()
        if let store = impressionStores[namespace] { return store }
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GravitySDK/visible-impressions", isDirectory: true)
        let store = VisibleImpressionStore(fileURL: root.appendingPathComponent(namespace + ".json"), log: logImpressionStore, loadsAsynchronously: true)
        impressionStores[namespace] = store
        return store
    }

    internal static func logImpressionStore(_ message: String) {
        // Store construction can occur before _instance exists. Defer logging to avoid
        // recursively initializing the singleton through GravityLogger's host listener.
        Task { @MainActor in GravityLogger.e("WRIMPStore", message, sendToBack: false) }
    }

    internal var impressionScope: String {
        let snapshot = repository.userForRequest(user)
        return (try? String(data: JSONEncoder().encode([section, snapshot.custom ?? "", snapshot.custom == nil ? snapshot.uid ?? "" : ""]), encoding: .utf8)) ?? ""
    }

    internal let presentationGate: InAppPresentationGate
    internal let visibleImpressionDelivery: VisibleImpressionDelivery
    private var _user: User?
    internal var user: User? { presentationGate.scoped { _user } }

    private func automaticRequest(_ pageContext: PageContext, newScreen: Bool)
        -> (InAppPresentationGate.Request, User?, UInt64, SessionManager.Snapshot) {
        presentationGate.scoped {
            if newScreen { presentationRevision.invalidate() }
            return (presentationGate.beginRequest(location: pageContext.location, newScreen: newScreen),
                    _user, presentationRevision.current, repository.sessionManager.snapshot(customUser: _user))
        }
    }
    // These process-wide settings also apply to the pre-initialize placeholder.
    private static let trackingConfiguration = TrackingConfiguration()

    /// Controls NoShow content fetching; tracking is always sent.
    public var isFetchContentOnTrack: Bool {
        get { Self.trackingConfiguration.fetchContent }
        set { Self.trackingConfiguration.fetchContent = newValue }
    }

    /// Maximum automatic/NoShow request age in seconds; negative values become zero.
    /// Automatic campaigns add their own delayTime to the age allowance before showing.
    /// Settings survive initialize(), including values set before initialization.
    public var staleContentTimeout: TimeInterval {
        get { Self.trackingConfiguration.timeout }
        set { Self.trackingConfiguration.timeout = max(0, newValue) }
    }

    internal var logListener: GravityLogListener?
    internal var proxyUrl: String? {
        get { SdkConfiguration.shared.snapshot.proxyUrl }
        set { SdkConfiguration.shared.update { $0.proxyUrl = newValue } }
    }
    private let notificationPermissionLock = NSLock()
    private var _notificationPermissionStatus = NotificationPermissionStatus.unknown
    internal var notificationPermissionStatus: NotificationPermissionStatus {
        get {
            notificationPermissionLock.lock()
            defer { notificationPermissionLock.unlock() }
            return _notificationPermissionStatus
        }
        set {
            notificationPermissionLock.lock()
            defer { notificationPermissionLock.unlock() }
            _notificationPermissionStatus = newValue
        }
    }

    private let presentationLock = NSLock()
    private var _isPresentationLocked = false
    private var isPresentationLocked: Bool {
        get {
            presentationLock.lock()
            defer { presentationLock.unlock() }
            return _isPresentationLocked
        }
        set {
            presentationLock.lock()
            defer { presentationLock.unlock() }
            _isPresentationLocked = newValue
        }
    }
    private var presentationLockListener: ((Bool) -> Void)?
    internal var presentationIsLocked: Bool { isPresentationLocked }

    private let repository: GravityRepository
    private let contentEventService = ContentEventService.instance
    private let productEventService = ProductEventService.instance

    /// `proxyUrl` is the route of every request, queued `/event` requests included, read at
    /// send time; it stays across later `initialize` calls. Nil removes the proxy (Gravity API),
    /// as on Android and in 1.3.1; on Flutter nil keeps it. Removing it is a route change too.
    /// A new or removed `proxyUrl` ends a configuration or network pause of the event queue (a
    /// server or `Retry-After` pause stays); the same route again changes nothing. Settings
    /// apply before the first `initialize` and survive later calls; nil options use defaults.
    public func setOptions(
        options: Options?,
        contentSettings: ContentSettings?,
        proxyUrl: String?
    ) {
        let config = SdkConfiguration.shared.update {
            $0.options = options ?? Options()
            $0.contentSettings = contentSettings ?? ContentSettings()
            $0.proxyUrl = proxyUrl
        }
        guard Self.isInitialized else { return }
        // Compared with the route the queue saw last, so the same proxyUrl set again (on every
        // screen) lifts nothing. Marked before returning: a configuration answer to a send begun
        // on the old route sets no pause (S9).
        let queue = Self.instance.offlineEventQueue
        if queue.routeChanged(config.proxyUrl) {
            queue.markConfigurationChange()
            Task { await queue.configurationMarked() }
        }
    }

    public func setUser(userId: String, sessionId: String) {
        guard checkInitialized() else { return }

        presentationGate.scoped {
            if _user?.custom != userId || _user?.ses != sessionId {
                eventIdentityLifetime.endInMemory()
                presentationGate.reset()
                presentationRevision.invalidate()
                repository.sessionManager.invalidate(previous: _user?.custom, next: userId)
                invalidateTooltip(identityChange: true)
                repository.invalidatePendingPresentations()
                formOpenings.invalidateForms()
            }
            let changed = _user?.custom != userId || _user?.ses != sessionId
            _user = User(custom: userId, ses: sessionId)
            if changed { GravityAnchorRegistry.identityChanged() }
        }
    }

    /// The server UID of the anonymous user, independent of `setUser` custom IDs.
    /// Waits for an anonymous session request already in flight; never starts one.
    /// Available before initialization. Reading a stored UID does not notify the listener.
    /// Returns nil if the calling task is cancelled.
    public func getUserId() async -> String? {
        await repository.sessionManager.getUserId()
    }

    /// Observes server UID changes on the main queue, including restore and reset
    /// (`nil`). Repeated server echoes are silent. Pass `nil` to unsubscribe.
    /// Registering does not replay the current UID; use `getUserId` to read it.
    public func setUserIdListener(_ listener: ((String?) -> Void)?) {
        repository.sessionManager.setListener(listener)
    }

    /// Clears the anonymous session, custom user and stored UID. The next request
    /// opens an anonymous session. Throws if storage refuses removal. The session
    /// and custom user remain cleared; the getter returns nil even if storage
    /// still contains the previous UID. Reset of a known UID still notifies the listener with nil.
    /// Pending deliveries are retained. Queue storage adds no identity API errors.
    /// Available before initialization.
    public func resetUser() async throws {
        try presentationGate.scoped {
            defer { repository.invalidatePendingPresentations() }
            try eventIdentityLifetime.end {
                _user = nil
                presentationGate.reset()
                presentationRevision.invalidate()
                defer { formOpenings.invalidateForms(); invalidateTooltip(identityChange: true); GravityAnchorRegistry.identityChanged() }
                try repository.sessionManager.resetUser()
            }
        }
    }

    /// Stores a previously obtained server UID, clears the session and custom
    /// user, and uses that UID on the next request. Surrounding whitespace is
    /// trimmed before storing. Empty/whitespace-only UIDs throw `invalidUserId`
    /// without changing identity. Storage errors are thrown after
    /// clearing the session/custom user; the previous UID remains in use and
    /// the volatile UserDefaults value is rolled back on a failed write.
    /// Pending deliveries are retained. Queue storage adds no identity API errors.
    /// Available before initialization.
    public func restoreUserId(_ uid: String) async throws {
        let restored = uid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !restored.isEmpty else {
            throw GravityUserIdError.invalidUserId
        }
        try presentationGate.scoped {
            defer { repository.invalidatePendingPresentations() }
            try eventIdentityLifetime.end {
                _user = nil
                presentationGate.reset()
                presentationRevision.invalidate()
                defer { formOpenings.invalidateForms(); invalidateTooltip(identityChange: true); GravityAnchorRegistry.identityChanged() }
                try repository.sessionManager.restoreUserId(restored)
            }
        }
    }

    internal var inlineSessions: SessionManager { repository.sessionManager }

    private func identitySnapshot() -> (User?, UInt64) {
        presentationGate.scoped { (_user, repository.sessionManager.generation) }
    }

    public func setNotificationPermissionStatus(
        status: NotificationPermissionStatus
    ) {
        guard checkInitialized() else { return }

        notificationPermissionStatus = status
    }

    public func setLogListener(_ listener: GravityLogListener?) {
        guard checkInitialized() else { return }

        self.logListener = listener
    }

    public func setPresentationLockListener(_ listener: ((Bool) -> Void)?) {
        guard checkInitialized() else { return }

        presentationLockListener = listener
    }

    public func lockPresentation() {
        guard checkInitialized() else { return }

        isPresentationLocked = true
        presentationRevision.invalidate()
        GravityLogger.i(
            prefix: Self.TAG,
            "Presentation lock called, presentation is now locked"
        )
        notifyPresentationLockListener(true)
    }

    public func unlockPresentation() {
        guard checkInitialized() else { return }

        isPresentationLocked = false
        GravityLogger.i(
            prefix: Self.TAG,
            "Presentation unlock called, presentation is now unlocked"
        )
        notifyPresentationLockListener(false)
        GravityAnchorRegistry.presentationUnlocked()
    }

    private func notifyPresentationLockListener(_ isLocked: Bool) {
        Task {
            await MainActor.run {
                self.presentationLockListener?(isLocked)
            }
        }
    }

    public func trackView(
        pageContext: PageContext,
        viewController: UIViewController? = nil
    ) {
        trackViewTask(pageContext: pageContext, viewController: viewController)
    }

    /// Automatic tasks must not retain an explicitly supplied host while waiting.
    private final class AutomaticPresentationTarget {
        weak var viewController: UIViewController?
        let wasSupplied: Bool

        init(_ viewController: UIViewController?) {
            self.viewController = viewController
            wasSupplied = viewController != nil
        }
    }

    @discardableResult
    internal func trackViewTask(
        pageContext: PageContext,
        viewController: UIViewController? = nil
    ) -> Task<Void, Never>? {
        guard checkInitialized() else { return nil }

        let startedAt = presentationTiming.now()
        let (request, requestUser, revision, raisedIdentity) = automaticRequest(pageContext, newScreen: true)
        let target = AutomaticPresentationTarget(viewController)
        let config = SdkConfiguration.shared.snapshot
        let configuration = visitConfiguration()
        return Task {
            do {
                guard
                    let campaignIdsResponse = await repository.visit(
                        pageContext: pageContext,
                        options: config.options,
                        customerUser: requestUser,
                        identityGeneration: raisedIdentity.generation,
                        raisedIdentity: raisedIdentity, configuration: configuration
                    )
                else { return }
                try await handleCampaignIdsResponse(
                    campaignIdsResponse,
                    pageContext,
                    target,
                    request: request,
                    requestUser: requestUser,
                    revision: revision,
                    identityGeneration: raisedIdentity.generation,
                    startedAt: startedAt
                )
            } catch {
                if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
                GravityLogger.e(Self.TAG, "trackView error", error)
            }
        }
    }

    public func triggerEvent(
        events: [TriggerEvent],
        pageContext: PageContext,
        viewController: UIViewController? = nil
    ) {
        triggerEventTask(events: events, pageContext: pageContext, viewController: viewController)
    }

    @discardableResult
    internal func triggerEventTask(
        events: [TriggerEvent],
        pageContext: PageContext,
        viewController: UIViewController? = nil
    ) -> Task<Void, Never>? {
        guard checkInitialized() else { return nil }
        // The event happened now; events without their own eventTime are sent with it
        // This instance's queue and its generation: the event is checked against the queue it
        // was raised for, also when another `initialize` comes before it is sent.
        let submission = eventSubmission()
        let queueIdentity = submission.queue.identityLifetime.snapshot()
        let raisedAt = Date()

        let startedAt = presentationTiming.now()
        let (request, requestUser, revision, raisedIdentity) = automaticRequest(pageContext, newScreen: false)
        let target = AutomaticPresentationTarget(viewController)
        return Task {
            let config = SdkConfiguration.shared.snapshot
            do {
                guard
                    let campaignIdsResponse = await repository.event(
                        events: events,
                        raisedAt: raisedAt,
                        pageContext: pageContext,
                        options: config.options,
                        customerUser: requestUser,
                        identityGeneration: raisedIdentity.generation,
                        raisedIdentity: raisedIdentity,
                        submission: submission,
                        queueIdentity: queueIdentity
                    )
                else { return }
                try await handleCampaignIdsResponse(
                    campaignIdsResponse,
                    pageContext,
                    target,
                    request: request,
                    requestUser: requestUser,
                    revision: revision,
                    identityGeneration: raisedIdentity.generation,
                    startedAt: startedAt
                )
            } catch {
                if error is CancellationError || Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
                GravityLogger.e(Self.TAG, "triggerEvent error", error)
            }
        }
    }

    /// Tracks a screen and tries campaigns by descending priority until one has root content.
    /// Failed content requests are logged and skipped. Only the returned response emits
    /// ContentLoadEvent callbacks and configured onLoad tracking URLs, as getContent does.
    /// No UI or impression/visible-impression events are sent automatically.
    /// Returns immediately after loading; delayTime is the chosen campaign's
    /// nonnegative delay in milliseconds for the host to wait before rendering.
    /// The load callback observes the same delay; json remains the raw /choose body.
    /// Returns nil if tracking fails, no candidate yields content, or the request becomes
    /// stale or its identity changes; task cancellation throws CancellationError.
    public func trackViewNoShow(
        pageContext: PageContext
    ) async throws -> GravityDataResponse<ContentResponse>? {
        try await fetchCampaignWithoutPresentation(pageContext: pageContext, events: nil)
    }

    /// Sends events and resolves content with the same semantics as trackViewNoShow.
    /// Returns loaded content immediately with the chosen campaign's delayTime in
    /// milliseconds (zero when absent or negative). The host waits and renders it.
    public func triggerEventNoShow(
        events: [TriggerEvent],
        pageContext: PageContext
    ) async throws -> GravityDataResponse<ContentResponse>? {
        try await fetchCampaignWithoutPresentation(pageContext: pageContext, events: events)
    }

    private struct HeadlessRequest {
        let user: User?
        let identity: SessionManager.Snapshot
        let startedAt: TimeInterval
        let options: Options
    }

    private func isHeadlessRequestCurrent(_ request: HeadlessRequest) -> Bool {
        presentationGate.scoped {
            Self._instance === self && repository.sessionManager.isCurrent(request.identity.generation)
                && ProcessInfo.processInfo.systemUptime - request.startedAt <= staleContentTimeout
        }
    }

    private func fetchCampaignWithoutPresentation(
        pageContext: PageContext,
        events: [TriggerEvent]?
    ) async throws -> GravityDataResponse<ContentResponse>? {
        try Task.checkCancellation()
        guard checkInitialized(), Self._instance === self else { return nil }
        let submission = eventSubmission()
        let queueIdentity = submission.queue.identityLifetime.snapshot()
        let raisedAt = Date()
        let config = SdkConfiguration.shared.snapshot
        let visitConfiguration = self.visitConfiguration()
        let request = presentationGate.scoped {
            HeadlessRequest(
                user: _user, identity: repository.sessionManager.snapshot(customUser: _user),
                startedAt: ProcessInfo.processInfo.systemUptime,
                options: config.options
            )
        }
        let response: CampaignIdsResponse?
        if let events {
            response = await repository.event(events: events, raisedAt: raisedAt,
                pageContext: pageContext, options: request.options, customerUser: request.user,
                raisedIdentity: request.identity, submission: submission, queueIdentity: queueIdentity)
        } else {
            response = await repository.visit(pageContext: pageContext,
                options: request.options, customerUser: request.user,
                raisedIdentity: request.identity, configuration: visitConfiguration)
        }
        try Task.checkCancellation()
        guard let response, isFetchContentOnTrack, isHeadlessRequestCurrent(request) else { return nil }

        let campaigns = response.campaigns.enumerated().sorted { lhs, rhs in
            let left = lhs.element.priority ?? 0
            let right = rhs.element.priority ?? 0
            return left == right ? lhs.offset < rhs.offset : left > right
        }
        for candidate in campaigns {
            try Task.checkCancellation()
            guard isFetchContentOnTrack, isHeadlessRequestCurrent(request) else { return nil }
            let result = await getContentByCampaignIdWithDetails(
                candidate.element.campaignId, pageContext,
                requestUser: request.user, identityGeneration: request.identity.generation,
                notifyContentLoaded: false
            )
            try Task.checkCancellation()
            guard isHeadlessRequestCurrent(request), isFetchContentOnTrack else { return nil }
            guard let result else { continue }
            let selected = result.data.prioritizingCampaign(candidate.element.campaignId)
            guard selected.data.first?.payload.first?.contents.contains(where: { $0.step == nil }) == true
            else { continue }
            let accepted = GravityDataResponse(data: selected, json: result.json,
                delayTime: candidate.element.delayTime ?? 0)
            // Acceptance is final before notifying the host, as in Flutter. Do not
            // suspend or recheck the deadline after emitting load side effects.
            for campaign in selected.data {
                for payload in campaign.payload {
                    for content in payload.contents {
                        contentEventService.sendContentLoaded(content, campaign, delayTime: accepted.delayTime)
                    }
                }
            }
            callbackContent(accepted)
            return accepted
        }
        return nil
    }

    /// Fetches content for a host-owned anchor without changing the tracked screen.
    /// Completion means presentation was scheduled or rejected, never tooltip dismissal.
    @MainActor public func fetchAnchorContent(selector: String, pageContext: PageContext? = nil,
                                              viewController: UIViewController) async {
        await fetchAnchorContent(selector: selector, pageContext: pageContext, host: WeakAnchorHost(viewController))
    }

    @MainActor internal func fetchAnchorContent(selector: String, pageContext: PageContext? = nil,
                                                host: WeakAnchorHost, requestingAnchor: GravityAnchorRegistration? = nil) async {
        guard checkInitialized(), Self.instance === self, !Task.isCancelled, host.isCurrent else { return }
        let registration = requestingAnchor ?? GravityAnchorRegistry.registeredAnchor(selector: selector)
        guard registration?.canStartRequest != false else { return }
        if GravityAnchorRegistry.selectorBusy(selector, except: registration) { registration?.markCandidateOnlyIfFresh(); return }
        if isPresentationLocked { registration?.deferUntilUnlock(pageContext: pageContext); return }
        registration?.beginFetch()
        defer {
            registration?.endFetch()
            if Self.instance !== self { registration?.identityChanged() }
        }
        func relevant() -> Bool {
            guard Self.instance === self, !Task.isCancelled else { return false }
            return true
        }
        anchorFetch: while relevant() {
            let requesterCurrent = registration.map { GravityAnchorRegistry.shared.isCurrent($0) } ?? host.isCurrent
            guard requesterCurrent || GravityAnchorRegistry.deliveryRegistration(selector: selector, requester: registration) != nil else { return }
            let (requestUser, generation) = identitySnapshot()
            let context = pageContext ?? PageContext(type: .other, data: [], location: "")
            let config = SdkConfiguration.shared.snapshot
            let response = await repository.chooseBySelector(selector: selector, options: config.options,
                contentSettings: config.contentSettings, customerUser: requestUser, pageContext: context,
                identityGeneration: generation, presentation: true, configuration: repository.configuration(for: self))
            guard relevant() else { return }
            if isPresentationLocked {
                registration?.deferUntilUnlock(pageContext: context)
                return
            }
            // Invalidated pending waiters return nil as well as stale successful responses.
            // Both must refetch under the newest identity without reporting an old error.
            if !repository.sessionManager.isCurrent(generation) { continue }
            let eligible = response?.data.filter { $0.selector == selector || $0.selector == nil } ?? []
            let candidates = eligible.flatMap { campaign in
                campaign.payload.indices.compactMap { index -> Campaign? in
                    guard let root = campaign.payload[index].contents.first(where: { $0.step == nil }) else { return nil }
                    if root.deliveryMethod == .snackBar,
                       root.templateSystemName == nil || root.templateSystemName == .unknown || root.variables?.frameUI == nil { return nil }
                    guard inAppPreparation != nil || root.canRenderInApp(anchored: true) else { return nil }
                    return campaign.prioritizingVariation(at: index)
                }
            }
            for campaign in candidates {
                guard let payload = campaign.payload.first,
                      let content = payload.contents.first(where: { $0.step == nil }) else { continue }
                if content.deliveryMethod != .tooltip && !host.isCurrent { return }
                guard ![.inline, .unknown].contains(content.deliveryMethod) else { continue }
                let protectionLoaded = await visibleImpressionDelivery.store?.waitUntilLoaded() ?? true
                guard relevant() else { return }
                if !repository.sessionManager.isCurrent(generation) { continue anchorFetch }
                guard protectionLoaded else { return }
                let request = presentationGate.passiveRequest()
                guard let reservation = presentationGate.reserve(campaignId: payload.campaignId, request: request, hostOwned: true) else { continue }
                var shown = false
                var waitingAnchor: TooltipPendingAnchor?
                defer {
                    if !shown { presentationGate.cancel(reservation) }
                    if !shown, let waitingAnchor { waitingAnchor.release(); pendingTooltipAnchors.removeValue(forKey: waitingAnchor.id) }
                }
                if content.deliveryMethod == .tooltip {
                    let binding = TooltipPendingAnchor(selector: selector, requester: registration,
                        valid: { [weak self] in
                            guard let self else { return false }
                            return Self.instance === self && self.repository.sessionManager.isCurrent(generation)
                        }, now: presentationTiming.now, sleep: presentationTiming.sleep,
                        expired: { [weak self, weak registration] id in
                            guard let self else { return }
                            registration?.ended(silently: true)
                            self.presentationGate.cancel(reservation)
                            self.pendingTooltips.removeAll { $0.binding.id == id }
                            self.pendingTooltipAnchors.removeValue(forKey: id)
                            self.drainTooltips()
                        })
                    waitingAnchor = binding; pendingTooltipAnchors[binding.id] = binding; binding.start()
                    let entry = PendingTooltip(content: content, campaign: campaign, pageContext: context, generation: generation,
                        binding: binding, reservation: reservation, contentIds: payload.contents.map(\.contentId))
                    shown = await attachTooltip(entry)
                } else {
                    let preparedResult = await Self.resolvedContent(content, campaign, preparation: inAppPreparation)
                    guard relevant() else { return }
                    if !repository.sessionManager.isCurrent(generation) { continue anchorFetch }
                    guard let prepared = preparedResult else { continue }
                    if isPresentationLocked { registration?.deferUntilUnlock(pageContext: context); return }
                    guard prepared.deliveryMethod == content.deliveryMethod else {
                        GravityLogger.i(prefix: "Preparation", "Warning: deliveryMethod changed; skipping anchored content")
                        continue
                    }
                    guard host.isCurrent, let controller = host.viewController,
                          !inAppPresentations.blocksTooltips, !(controller is GravityInAppHost) else { return }
                    if [.modal, .bottomSheet, .fullScreen].contains(prepared.deliveryMethod), activeTooltipScope?.hasOwners == true { return }
                    shown = presentationGate.present(reservation, contentIds: payload.contents.map(\.contentId) + [prepared.contentId]) {
                        self.showBackendContent(controller, prepared, campaign)
                    }
                }
                if !shown && !repository.sessionManager.isCurrent(generation) { continue anchorFetch }
                if shown { return }
            }
            return
        }
    }

    @MainActor private func queueTooltip(_ entry: PendingTooltip) -> Bool {
        entry.binding.setQueued(true)
        guard entry.binding.isValid else { return false }
        pendingTooltips.append(entry)
        return true
    }

    @MainActor private func attachTooltip(_ entry: PendingTooltip, fromQueue: Bool = false) async -> Bool {
        if !fromQueue && tooltip == nil && (drainingTooltips || activeTooltipScope?.hasOwners == true) { return queueTooltip(entry) }
        if let current = tooltip, current.presentation.isOpen, current.selector != entry.binding.selector { return queueTooltip(entry) }
        entry.binding.setQueued(false)
        while entry.binding.isValid, !Task.isCancelled {
            guard !isPresentationLocked, !inAppPresentations.blocksTooltips else {
                if isPresentationLocked { entry.binding.eligible?.deferUntilUnlock(pageContext: entry.pageContext) }
                return false
            }
            guard let anchor = await entry.binding.wait() else { return false }
            guard entry.binding.isValid, !Task.isCancelled else { return false }
            guard entry.binding.eligible?.id == anchor.id else { continue }
            if let current = tooltip, current.presentation.isOpen, current.anchorID != anchor.id { return queueTooltip(entry) }
            if !entry.preparationCompleted {
                entry.preparationCompleted = true
                entry.prepared = await Self.resolvedContent(entry.content, entry.campaign, preparation: inAppPreparation)
            }
            guard entry.binding.isValid, !Task.isCancelled else { return false }
            if isPresentationLocked { anchor.deferUntilUnlock(pageContext: entry.pageContext); return false }
            guard let content = entry.prepared else { return false }
            guard content.deliveryMethod == .tooltip else {
                GravityLogger.i(prefix: "Preparation", "Warning: deliveryMethod changed; skipping anchored content")
                return false
            }
            guard content.variables?.elements?.contains(where: { element in
                switch element.type {
                case .text: return !(element.text ?? "").isEmpty
                case .image: return !(element.src ?? "").isEmpty
                case .button, .webview: return true
                case .productsContainer: return content.products?.slots?.isEmpty == false
                case .itemsContainer:
                    return element.itemCard != nil && content.items != nil && (content.items?.isEmpty == false ||
                        (element.style.size?.height ?? 0) > 0 || (element.style.rowSpacing ?? 0) > 0)
                default: return false
                }
            }) == true else { return false }
            guard entry.binding.eligible?.id == anchor.id else { continue }
            guard let host = anchor.controller else { continue }
            let generation = entry.generation
            let candidate = GravityTooltipPresentation(sdk: self, host: host, anchor: anchor,
                content: content, campaign: entry.campaign, pageContext: entry.pageContext,
                valid: { [weak self] in
                    guard let self else { return false }
                    return Self.instance === self && self.repository.sessionManager.isCurrent(generation)
                }, now: presentationTiming.now, didRemove: { [weak self] removed in
                    guard let self, self.tooltip === removed else { return }
                    self.tooltip = nil; self.drainTooltips()
                })
            let stable = await candidate.waitUntilStable()
            guard entry.binding.isValid, !Task.isCancelled else { return false }
            if isPresentationLocked { anchor.deferUntilUnlock(pageContext: entry.pageContext); return false }
            guard !inAppPresentations.blocksTooltips else { return false }
            guard stable, candidate.isUsable, entry.binding.eligible?.id == anchor.id else { candidate.invalidate(); continue }
            guard candidate.measure() else { anchor.ended(silently: true); candidate.invalidate(); return false }
            if !fromQueue && tooltip == nil && (drainingTooltips || activeTooltipScope?.hasOwners == true) { return queueTooltip(entry) }
            if let current = tooltip, current.presentation.isOpen, current.anchorID != anchor.id { return queueTooltip(entry) }
            let attached = presentationGate.present(entry.reservation, contentIds: entry.contentIds + [content.contentId]) {
                // Check every side-effect-free attachment condition before
                // closing the old presentation. A host close callback can still
                // deliberately tear down this host/identity; that cancels the
                // replacement rather than resurrecting the obsolete tooltip.
                guard candidate.canAttach(measured: true) else { candidate.invalidate(); return false }
                let previous = self.tooltip
                candidate.takeAnchorOwnership(from: previous)
                previous?.close()
                self.tooltip = candidate
                guard candidate.attach(measured: true) else {
                    candidate.invalidate()
                    if self.tooltip === candidate {
                        self.tooltip = nil
                        self.drainTooltips()
                    }
                    return false
                }
                return true
            }
            if attached { entry.binding.release(); pendingTooltipAnchors.removeValue(forKey: entry.binding.id) }
            return attached
        }
        return false
    }

    @MainActor private func drainTooltips() {
        guard !drainingTooltips, tooltip == nil, activeTooltipScope?.hasOwners != true,
              !inAppPresentations.blocksTooltips else { return }
        drainingTooltips = true
        Task { @MainActor in
            defer { drainingTooltips = false }
            while tooltip == nil, !inAppPresentations.blocksTooltips, !pendingTooltips.isEmpty {
                let next = pendingTooltips.removeFirst()
                if !(await attachTooltip(next, fromQueue: true)) {
                    presentationGate.cancel(next.reservation)
                    next.binding.release(); pendingTooltipAnchors.removeValue(forKey: next.binding.id)
                }
            }
        }
    }

    private func invalidateTooltip(identityChange: Bool = false) {
        let remove: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            for pending in self.pendingTooltips { self.presentationGate.cancel(pending.reservation) }
            self.pendingTooltips.removeAll()
            for pending in Array(self.pendingTooltipAnchors.values) { pending.cancel() }
            self.pendingTooltipAnchors.removeAll()
            if identityChange { self.tooltip?.invalidateForIdentityChange() }
            else { self.tooltip?.invalidate() }
        }
        if Thread.isMainThread { MainActor.assumeIsolated { remove() } }
        else { DispatchQueue.main.async { remove() } }
    }

    @MainActor internal func registerTooltip(_ content: CampaignContent, _ campaign: Campaign,
        impression: ModalImpressionSession, shouldTrack: @escaping () -> Bool,
        performDismiss: @escaping (@escaping (Bool) -> Void) -> Void) -> InAppPresentation {
        weak var registered: InAppPresentation?
        let presentation = InAppPresentation(willClose: { impression.explicitClose() }, performDismiss: performDismiss) { [weak self] success in
            guard let self else { return }
            self.inAppPresentations.remove(registered, contentId: content.contentId)
            if success && shouldTrack() { self.tooltipClosed(content, campaign) }
        }
        registered = presentation
        return presentation
    }

    @MainActor internal func tooltipAttached(_ presentation: InAppPresentation, content: CampaignContent, scope: TooltipPresentationScope?) {
        activeTooltipScope = scope
        inAppPresentations.register(presentation, contentId: content.contentId)
    }

    // Tracking URLs are already bound to the response identity. Capture the SDK's
    // transport credentials before scheduling so reinitialization cannot retarget them.
    private func tooltipTrack(_ action: ContentActionModel?, _ content: CampaignContent) {
        guard let action else { return }
        if case .unknown = action.action { return }
        guard
              let event = content.events?.first(where: { $0.type == action.action }) else { return }
        let urls = event.urls, apiKey = self.apiKey, repository = self.repository
        Task { do { try await repository.trackEngagementEvent(urls: urls, apiKey: apiKey) }
            catch {
                guard !ReportPolicy.isCancellation(error) else { return }
                GravityLogger.e(Self.TAG, "Tooltip tracking failed", error)
            } }
    }
    internal func tooltipImpression(_ content: CampaignContent, _ campaign: Campaign) {
        // UI impressions are re-entrant: the candidate is already the current
        // tooltip so an identity change removes it synchronously. Non-UI callers
        // (including diagnostics) retain normal main-thread callback dispatch.
        let event = ContentImpressionEvent(content: content, campaign: campaign)
        if Thread.isMainThread { gravityEventCallback?(event) }
        else { callbackTrackingEvent(event) }
        tooltipTrack(content.variables?.onImpression, content)
    }
    @MainActor private func tooltipClosed(_ content: CampaignContent, _ campaign: Campaign) {
        gravityEventCallback?(ContentCloseEvent(content: content, campaign: campaign))
        tooltipTrack(content.variables?.onClose, content)
    }

    /// - Parameter rules: Recommendation rules for this request, for example the
    ///   catalog filters the user applied. `nil` sends no rules.
    public func getContentBySelector(
        selector: String,
        pageContext: PageContext,
        rules: [RtRule]? = nil
    ) async -> ContentResponse? {
        await getContentBySelector(selector: selector, pageContext: pageContext, rules: rules, forInlinePlacement: false)
    }

    internal func getContentBySelector(
        selector: String, pageContext: PageContext, rules: [RtRule]?, forInlinePlacement: Bool, expectedGeneration: UInt64? = nil, placeholderId: String? = nil
    ) async -> ContentResponse? {
        guard checkInitialized() else { return nil }
        let (requestUser, generation) = identitySnapshot()
        guard expectedGeneration == nil || expectedGeneration == generation else { return nil }
        let owner = repository.sessionManager.contentIdentity
        let config = SdkConfiguration.shared.snapshot
        guard let response = await repository.chooseBySelector(selector: selector, options: config.options,
            contentSettings: config.contentSettings, customerUser: requestUser, pageContext: pageContext,
            identityGeneration: generation, rules: rules, configuration: repository.configuration(for: self)), repository.sessionManager.isCurrent(generation) else { return nil }
        let loaded = forInlinePlacement ? response.preparingInlineVisibility(placeholderId: placeholderId, isCurrent: { [sessions = repository.sessionManager] in sessions.isIdentityCurrent(owner) }) : response
        if forInlinePlacement, Task.isCancelled { return nil }
        await sendContentLoaded(loaded, isValid: { self.repository.sessionManager.isCurrent(expectedGeneration ?? generation) })
        return repository.sessionManager.isCurrent(generation) ? loaded : nil
    }

    /// Same as `getContentBySelector`, plus the raw JSON of the same response,
    /// for rendering the content yourself. Does not show anything. delayTime is 0.
    public func getContentBySelectorWithDetails(
        selector: String,
        pageContext: PageContext,
        rules: [RtRule]? = nil
    ) async -> GravityDataResponse<ContentResponse>? {
        guard checkInitialized() else { return nil }

        let (requestUser, identityGeneration) = identitySnapshot()
        let config = SdkConfiguration.shared.snapshot
        guard
            let response = await repository.chooseBySelectorWithDetails(
                selector: selector,
                options: config.options,
                contentSettings: config.contentSettings,
                customerUser: requestUser,
                pageContext: pageContext,
                identityGeneration: identityGeneration,
                rules: rules,
                configuration: repository.configuration(for: self)
            )
        else { return nil }

        guard repository.sessionManager.isCurrent(identityGeneration) else { return nil }
        await sendContentLoaded(response.data)
        guard repository.sessionManager.isCurrent(identityGeneration) else { return nil }
        callbackContent(response)
        return response
    }

    /// - Parameter rules: Recommendation rules for this request. `nil` sends no rules.
    public func getContentByGroupSelector(
        groupSelector: String,
        pageContext: PageContext,
        rules: [RtRule]? = nil
    ) async -> ContentResponse? {
        await getContentByGroupSelector(groupSelector: groupSelector, pageContext: pageContext, rules: rules, forInlinePlacement: false)
    }

    internal func getContentByGroupSelector(
        groupSelector: String, pageContext: PageContext, rules: [RtRule]?, forInlinePlacement: Bool, expectedGeneration: UInt64? = nil
    ) async -> ContentResponse? {
        guard checkInitialized() else { return nil }

        let (requestUser, identityGeneration) = identitySnapshot()
        guard expectedGeneration == nil || expectedGeneration == identityGeneration else { return nil }
        let owner = repository.sessionManager.contentIdentity
        let config = SdkConfiguration.shared.snapshot
        guard
            let response = await repository.chooseByGroup(
                group: groupSelector,
                options: config.options,
                contentSettings: config.contentSettings,
                customerUser: requestUser,
                pageContext: pageContext,
                identityGeneration: identityGeneration,
                rules: rules,
                configuration: repository.configuration(for: self)
            )
        else { return nil }

        guard repository.sessionManager.isCurrent(identityGeneration) else { return nil }
        let loaded = forInlinePlacement ? response.preparingInlineVisibility(isCurrent: { [sessions = repository.sessionManager] in sessions.isIdentityCurrent(owner) }) : response
        await sendContentLoaded(loaded, isValid: { self.repository.sessionManager.isCurrent(identityGeneration) })
        guard repository.sessionManager.isCurrent(identityGeneration) else { return nil }
        return loaded
    }

    private func handleCampaignIdsResponse(
        _ response: CampaignIdsResponse,
        _ pageContext: PageContext,
        _ target: AutomaticPresentationTarget,
        request: InAppPresentationGate.Request,
        requestUser: User?,
        revision: UInt64,
        identityGeneration: UInt64,
        startedAt: TimeInterval
    ) async throws {
        guard presentationGate.isCurrent(request), !response.campaigns.isEmpty,
              automaticContentIsFresh(startedAt: startedAt) else { return }
        if let store = visibleImpressionDelivery.store, !(await store.waitUntilLoaded()) {
            try Task.checkCancellation()
            GravityLogger.e(Self.TAG, "WRIMP restore timed out; automatic presentation request ended without a protection decision", sendToBack: false)
            return
        }
        try Task.checkCancellation()
        guard presentationGate.isCurrent(request) else { return }
        weak var targetViewController: UIViewController?
        if target.wasSupplied {
            targetViewController = target.viewController
        } else {
            targetViewController = await self.getTopViewController()
        }
        guard targetViewController != nil else { return }

        let sortedByPriority = response.campaigns.sorted {
            $0.priority ?? 0 > $1.priority ?? 0
        }

        var startedAt = startedAt
        for campaignId in sortedByPriority {
            guard presentationGate.isCurrent(request) else { return }
            guard let reservation = presentationGate.reserve(campaignId: campaignId.campaignId, request: request) else { continue }
            var shown = false
            defer { if !shown { presentationGate.cancel(reservation) } }
            guard
                let result = await getContentByCampaignId(
                    campaignId.campaignId,
                    pageContext,
                    requestUser: requestUser,
                    identityGeneration: identityGeneration
                )
            else { continue }

            // A later variation must not replace the first one when that is empty on purpose.
            let isEmptyOnPurpose = result.campaignLocation(campaignId.campaignId) { _ in false }
                .map { result.data[$0.campaign].payload[$0.variation].isEmptyOnPurpose(selector: result.data[$0.campaign].selector) } ?? false
            let selected = result.prioritizingCampaign(campaignId.campaignId) {
                !isEmptyOnPurpose && (self.inAppPreparation != nil || $0.canRenderInApp())
            }
            guard let campaign = selected.data.first,
                let payload = campaign.payload.first
            else {
                continue
            }

            // Automatic campaigns open at the root, never at a later step left after decoding.
            guard let content = payload.contents.first(where: { $0.step == nil }) else {
                continue
            }

            // Only automatic campaigns accepted at the root emit load notifications.
            await sendContentLoaded(selected)
            guard repository.sessionManager.isCurrent(identityGeneration) else { continue }

            guard isEmptyOnPurpose || inAppPreparation != nil || content.hasRenderableElements else {
                // Empty roots release their reservation through defer without waiting or showing.
                // Invalidated automatic requests must still stop before selecting another candidate.
                try Task.checkCancellation()
                guard Self._instance === self,
                      presentationRevision.current == revision,
                      presentationGate.isCurrent(request), !isPresentationLocked,
                      repository.sessionManager.isCurrent(identityGeneration),
                      let targetViewController,
                      await isViewControllerActive(targetViewController) else { return }
                continue
            }

            let budgetPausedAt = presentationTiming.now()
            if let duration = campaignDelayNanoseconds(campaignId.delayTime) {
                let timing = campaignDelayTiming
                let sum = timing.now().addingReportingOverflow(duration)
                let deadline = sum.overflow ? UInt64.max : sum.partialValue
                while true {
                    let now = timing.now()
                    guard now < deadline else { break }
                    let interval = min(deadline - now, 100_000_000)
                    try await timing.sleep(interval)
                    // Invalidated waits release their reservation through defer,
                    // rather than retaining loaded content for the entire delay.
                    guard Self._instance === self,
                          presentationRevision.current == revision,
                          presentationGate.isCurrent(request), !isPresentationLocked,
                          repository.sessionManager.isCurrent(identityGeneration),
                          targetViewController != nil else { return }
                }
            }

            guard automaticContentIsFresh(startedAt: startedAt, delayTime: campaignId.delayTime ?? 0),
                  let targetViewController,
                  await isViewControllerActive(targetViewController) else {
                return
            }

            if isPresentationLocked {
                GravityLogger.i(
                    prefix: Self.TAG,
                    "Presentation is locked, skipped content for campaign \(campaignId.campaignId)"
                )
                return
            }

            try Task.checkCancellation()
            shown = await prepareAndShowBackendContent(
                targetViewController, content, campaign, revision: revision,
                reservation: reservation, isEmptyOnPurpose: isEmptyOnPurpose,
                contentIds: payload.contents.map { $0.contentId }, pageContext: pageContext,
                // Age is accepted before preparation; identity must remain valid throughout it.
                isValid: { self.repository.sessionManager.isCurrent(identityGeneration) }
            )
            if shown { return }
            // An inactive app keeps the empty variation for the next entry instead of opening another campaign.
            if isEmptyOnPurpose, !(await isForegroundActive(targetViewController)) { return }
            // Delay and preparation of a rejected candidate do not age the next candidate.
            let presentationWait = presentationTiming.now() - budgetPausedAt
            if presentationWait > 0 { startedAt += presentationWait }
        }
    }

    /// Match the actual nonnegative, saturated wait without overflowing an extended deadline.
    private func automaticContentIsFresh(startedAt: TimeInterval, delayTime: Int = 0) -> Bool {
        let elapsed = presentationTiming.now() - startedAt
        let timeout = staleContentTimeout
        guard elapsed > timeout else { return true }
        let delay = TimeInterval(campaignDelayNanoseconds(delayTime) ?? 0) / 1_000_000_000
        return elapsed - timeout <= delay
    }

    @MainActor internal func prepareAndShowBackendContent(
        _ viewController: UIViewController,
        _ content: CampaignContent,
        _ campaign: Campaign,
        revision: UInt64,
        reservation: InAppPresentationGate.Reservation? = nil,
        isEmptyOnPurpose: Bool = false,
        contentIds: [String] = [],
        pageContext: PageContext? = nil,
        formSession: FormSession? = nil,
        formOwner: UUID? = nil,
        impressionSession: ModalImpressionSession? = nil,
        item: Item? = nil,
        isValid: () -> Bool = { true }
    ) async -> Bool {
        guard isValid(), canPresent(viewController, revision: revision) else { return false }

        guard let prepared = await Self.resolvedContent(content, campaign, preparation: isEmptyOnPurpose ? nil : inAppPreparation) else {
            GravityLogger.i(prefix: Self.TAG, "In-app preparation skipped content \(content.contentId)")
            return false
        }

        // Revalidate on the UI actor immediately before presenting, after the asynchronous work.
        guard isValid(), canPresent(viewController, revision: revision) else { return false }
        if let reservation {
            // One in-app at a time: nothing opens while a controller is presented over the
            // screen, and a snackbar also waits for any SDK in-app, including a snackbar.
            guard !inAppPresentations.blocksTooltips, !(viewController is GravityInAppHost),
                  !viewController.isBeingPresented, viewController.presentedViewController == nil,
                  prepared.deliveryMethod != .snackBar || !inAppPresentations.containsOpen else { return false }
            // An empty variation without a type is checked like a modal.
            if [.modal, .bottomSheet, .fullScreen].contains(prepared.deliveryMethod) || (isEmptyOnPurpose && prepared.hasNoType),
               activeTooltipScope?.hasOwners == true { return false }
            return presentationGate.present(reservation, contentIds: contentIds + [prepared.contentId]) {
                guard isValid() else { return false }
                if isEmptyOnPurpose {
                    // Counted when a window would have opened. No window is left to wait for an inactive app.
                    return self.isForegroundActive(viewController) && self.contentEventService.sendModalVisibleImpression(
                        prepared, campaign, sdk: self, openingId: UUID(), scope: self.impressionScope, notifies: false)
                }
                return self.showBackendContent(viewController, prepared, campaign, impressionSession: impressionSession, item: item,
                    pageContext: pageContext, formSession: formSession, formOwner: formOwner, bindingContent: content)
            }
        }
        return showBackendContent(viewController, prepared, campaign, impressionSession: impressionSession, item: item,
            pageContext: pageContext, formSession: formSession, formOwner: formOwner, bindingContent: content)
    }

    /// Without a preparation handler, campaigns pass through unchanged — existing campaigns and
    /// `productFilter` keep their current behavior. Extracted as a pure, static function so the
    /// no-handler passthrough and the delegation to `InAppPreparation.prepare` are directly
    /// testable without the surrounding network/presentation pipeline.
    internal static func resolvedContent(
        _ content: CampaignContent,
        _ campaign: Campaign,
        preparation: InAppPreparation?
    ) async -> CampaignContent? {
        guard let preparation else { return content }
        return await preparation.prepare(content, campaign)
    }

    @MainActor private func canPresent(_ viewController: UIViewController, revision: UInt64) -> Bool {
        GravitySDK.instance === self && presentationRevision.canPresent(expected: revision,
            active: isViewControllerActive(viewController), locked: isPresentationLocked,
            cancelled: Task.isCancelled)
    }

    public func sendContentEngagement(engagement: ContentEngagement) {
        guard checkInitialized() else { return }

        switch engagement {
        case let engagement as ContentImpressionEngagement:
            contentEventService.sendContentImpression(
                engagement.content,
                engagement.campaign,
                callbackTrackingEvent: false
            )
        case let engagement as ContentVisibleImpressionEngagement:
            contentEventService.sendContentVisibleImpression(
                engagement.content,
                engagement.campaign,
                callbackTrackingEvent: false
            )
        case let engagement as ContentCloseEngagement:
            contentEventService.sendContentClosed(
                engagement.content,
                engagement.campaign,
                callbackTrackingEvent: false
            )
        case let engagement as ContentClickEngagement:
            contentEventService.sendContentClick(engagement.content)
        default:
            break
        }
    }

    public func sendProductEngagement(engagement: ProductEngagement) {
        guard checkInitialized() else { return }

        switch engagement {
        case let engagement as ProductClickEngagement:
            productEventService.sendProductClick(
                engagement.slot,
                engagement.content,
                engagement.campaign,
                callbackTrackingEvent: false
            )
        case let engagement as ProductVisibleImpressionEngagement:
            productEventService.sendProductVisibleImpression(
                engagement.slot,
                engagement.content,
                engagement.campaign,
                callbackTrackingEvent: false
            )
        default:
            break
        }
    }

    /// Closes the visible SDK in-app with this contentId. Completion runs on the UI thread
    /// after dismissal; false means no matching presentation was available or a host cover prevents removal. Inline widgets are unaffected.
    public func dismissInApp(contentId: String, completion: @escaping (Bool) -> Void = { _ in }) {
        guard checkInitialized() else {
            Task { @MainActor in completion(false) }
            return
        }
        Task { @MainActor in
            self.inAppPresentations.dismiss(contentId: contentId, completion: completion)
        }
    }

    @MainActor internal func registerInApp(
        _ content: CampaignContent, _ campaign: Campaign,
        impressionSession: ModalImpressionSession? = nil,
        shouldTrackClose: @escaping () -> Bool = { true },
        formOpening: FormOpening? = nil,
        canDismiss: @escaping () -> Bool = { true },
        performDismiss: @escaping (@escaping (Bool) -> Void) -> Void
    ) -> InAppPresentation {
        weak var registered: InAppPresentation?
        let attachment = impressionSession?.tooltipScope.map(TooltipPresentationAttachment.init)
        let presentation = InAppPresentation(canDismiss: canDismiss, willClose: {
            // explicitClose cannot confirm an unobserved frame and is once-only.
            // Identity-invalid sessions reject confirmation inside the session.
            impressionSession?.explicitClose()
            formOpening?.controller?.view.endEditing(true)
        }, performDismiss: performDismiss) { [weak self] success in
            guard let self = self else { return }
            self.inAppPresentations.remove(registered, contentId: content.contentId)
            if success { attachment?.finish() }
            if let opening = formOpening {
                if success { self.finishFormOpeningRemoval(opening, shouldTrack: shouldTrackClose()) }
            } else if success && shouldTrackClose() { self.contentEventService.sendContentClosed(content, campaign) }
            else { self.presentationGate.closed(contentId: content.contentId) }
            self.drainTooltips()
        }
        registered = presentation
        formOpening?.onExternalDismiss = { [weak self, weak formOpening] in
            guard let self, let opening = formOpening else { return }
            self.finishFormOpeningRemoval(opening, shouldTrack: shouldTrackClose())
            opening.presentation?.close()
        }
        let blocksTooltips = [DeliveryMethod.modal, .bottomSheet, .fullScreen].contains(content.deliveryMethod)
        inAppPresentations.register(presentation, contentId: content.contentId, blocksTooltips: blocksTooltips)
        return presentation
    }

    /// - Parameter rules: Recommendation rules for this request. `nil` sends no rules.
    public func getContentByCampaignId(
        _ campaignId: String,
        _ pageContext: PageContext,
        rules: [RtRule]? = nil
    ) async -> ContentResponse? {
        let (requestUser, generation) = identitySnapshot()
        return await fetchCampaignContent(campaignId, pageContext, requestUser: requestUser,
                                          identityGeneration: generation, rules: rules, presentation: false)
    }

    /// Same as `getContentByCampaignId`, plus the raw JSON of the same response,
    /// for rendering the content yourself. Does not show anything. delayTime is 0.
    public func getContentByCampaignIdWithDetails(
        _ campaignId: String,
        _ pageContext: PageContext,
        rules: [RtRule]? = nil
    ) async -> GravityDataResponse<ContentResponse>? {
        let (requestUser, identityGeneration) = identitySnapshot()
        return await getContentByCampaignIdWithDetails(campaignId, pageContext,
            requestUser: requestUser, identityGeneration: identityGeneration, rules: rules)
    }

    private func getContentByCampaignId(
        _ campaignId: String,
        _ pageContext: PageContext,
        requestUser: User?,
        identityGeneration: UInt64
    ) async -> ContentResponse? {
        await fetchCampaignContent(campaignId, pageContext, requestUser: requestUser,
                                   identityGeneration: identityGeneration, rules: nil, presentation: true,
                                   notifyContentLoaded: false)
    }

    private func fetchCampaignContent(
        _ campaignId: String, _ pageContext: PageContext, requestUser: User?,
        identityGeneration: UInt64, rules: [RtRule]?, presentation: Bool, notifyContentLoaded: Bool = true
    ) async -> ContentResponse? {
        guard checkInitialized() else { return nil }
        let config = SdkConfiguration.shared.snapshot
        guard let response = await repository.chooseByCampaignId(campaignId: campaignId, options: config.options,
            contentSettings: config.contentSettings, customerUser: requestUser, pageContext: pageContext,
            identityGeneration: identityGeneration, rules: rules, presentation: presentation, configuration: repository.configuration(for: self)),
            repository.sessionManager.isCurrent(identityGeneration) else { return nil }
        if notifyContentLoaded { await sendContentLoaded(response) }
        return repository.sessionManager.isCurrent(identityGeneration) ? response : nil
    }

    private func getContentByCampaignIdWithDetails(
        _ campaignId: String,
        _ pageContext: PageContext,
        requestUser: User?,
        identityGeneration: UInt64,
        notifyContentLoaded: Bool = true,
        rules: [RtRule]? = nil
    ) async -> GravityDataResponse<ContentResponse>? {
        guard checkInitialized() else { return nil }

        let config = SdkConfiguration.shared.snapshot
        guard
            let response = await repository.chooseByCampaignIdWithDetails(
                campaignId: campaignId,
                options: config.options,
                contentSettings: config.contentSettings,
                customerUser: requestUser,
                pageContext: pageContext,
                identityGeneration: identityGeneration,
                rules: rules,
                configuration: repository.configuration(for: self)
            )
        else { return nil }

        guard repository.sessionManager.isCurrent(identityGeneration) else { return nil }
        if notifyContentLoaded { await sendContentLoaded(response.data) }
        guard repository.sessionManager.isCurrent(identityGeneration) else { return nil }
        if notifyContentLoaded { callbackContent(response) }
        return response
    }

    private func sendContentLoaded(_ response: ContentResponse, isValid: @escaping () -> Bool = { true }) async {
        await withTaskGroup(of: Void.self) { group in
            for campaign in response.data {
                for payload in campaign.payload {
                    for content in payload.contents {
                        group.addTask {
                            self.contentEventService.sendContentLoaded(
                                content,
                                campaign, isValid: isValid
                            )
                        }
                    }
                }
            }
        }
    }

    @discardableResult
    @MainActor internal func showBackendContent(
        _ viewController: UIViewController,
        _ content: CampaignContent,
        _ campaign: Campaign,
        impressionSession: ModalImpressionSession? = nil,
        item: Item? = nil,
        pageContext: PageContext? = nil,
        formSession: FormSession? = nil,
        formOwner: UUID? = nil,
        bindingContent: CampaignContent? = nil,
        formTransitionCover: FormTransitionCover? = nil
    ) -> Bool {
        guard content.canRenderInApp() else { return false }
        let opening = impressionSession ?? makeModalImpressionSession(content, campaign)
        let presenter = viewController
        let binding = bindingContent ?? content
        let hostForms = [.modal, .bottomSheet, .fullScreen].contains(content.deliveryMethod)
        let containsForms = (campaign.payload.flatMap(\.contents) + [content]).contains { candidate in
            candidate.variables?.elements?.contains { $0.formInput != nil || $0.onClick?.action == .submitForm } == true
        }
        let form: FormOpening?
        if hostForms || (content.deliveryMethod == .snackBar && formSession != nil) {
            let generation = repository.sessionManager.generation
            let session = formSession ?? FormSession(pageContext: pageContext ?? PageContext(type: .other, data: [], location: ""),
                hasFormElements: containsForms, isValid: { [weak self] in
                    guard let self else { return false }
                    return GravitySDK.instance === self && self.repository.sessionManager.isCurrent(generation)
                })
            guard !session.isFinished else { return false }
            form = FormOpening(session: session, content: content, binding: binding, campaign: campaign, owner: formOwner)
            form?.host = presenter
            form?.impression = opening
            form?.transitionCover = formTransitionCover
            if let form { formOpenings.register(form) }
        } else { form = nil }
        switch content.deliveryMethod {
        case .fullScreen: showFullScreen(content, campaign, presenter, impressionSession: opening, item: item, formOpening: form)
        case .modal: showModal(content, campaign, presenter, impressionSession: opening, item: item, formOpening: form)
        case .bottomSheet: showBottomSheet(content, campaign, presenter, impressionSession: opening, item: item, formOpening: form)
        case .snackBar:
            // Steps that share an opening may show while its previous step remains open.
            if impressionSession == nil, inAppPresentations.containsOpen {
                GravityLogger.i(prefix: Self.TAG, "In-app already open, skipped content \(content.contentId)")
                return false
            }
            guard let template = content.templateSystemName, template != .unknown,
                  content.variables?.frameUI != nil, viewController.viewIfLoaded?.window != nil else { return false }
            showSnackbar(content, campaign, viewController, impressionSession: opening, formOpening: form)
        case .tooltip, .inline, .unknown: return false
        }
        if hostForms, let form, (containsForms || form.session.hasFormElements),
           form.controller?.presentingViewController == nil { return false }
        if containsForms { form?.session.enableForms() }
        if hostForms { form?.session.didShow(elements: content.variables?.elements ?? []) }
        return true
    }

    @MainActor internal func makeModalImpressionSession(
        _ content: CampaignContent, _ campaign: Campaign
    ) -> ModalImpressionSession {
        let identityGeneration = presentationGate.scoped { repository.sessionManager.generation }
        let openingId = UUID()
        let scope = content.deliveryMethod == .tooltip ? TooltipPresentationScope(gate: presentationGate, contentId: content.contentId,
            valid: { [weak self] in
                guard let self else { return false }
                return GravitySDK.instance === self && self.repository.sessionManager.isCurrent(identityGeneration)
            }, finished: { [weak self] in Task { @MainActor in self?.drainTooltips() } }) : nil
        return ModalImpressionSession(confirm: { [self] in
            presentationGate.scoped {
                guard repository.sessionManager.isCurrent(identityGeneration) else { return false }
                return contentEventService.sendModalVisibleImpression(content, campaign, sdk: self,
                    openingId: openingId, scope: impressionScope,
                    trackingApiKey: content.deliveryMethod == .tooltip ? apiKey : nil)
            }
        }, release: { [weak self] in self?.presentationGate.closed(contentId: content.contentId) }, valid: { [weak self] in
            guard let self else { return false }
            return self.presentationGate.scoped {
                self.repository.sessionManager.isCurrent(identityGeneration)
            }
        }, tooltipScope: scope)
    }

    @MainActor private func showFullScreen(
        _ content: CampaignContent,
        _ campaign: Campaign,
        _ viewController: UIViewController,
        impressionSession: ModalImpressionSession,
        item: Item? = nil,
        formOpening: FormOpening? = nil
    ) {
        weak var presentedController: UIViewController?
        // The next step continues this showing: replacing the current step is not a close.
        var replacedByStep = false
        let presentation = registerInApp(content, campaign, impressionSession: impressionSession,
            shouldTrackClose: { impressionSession.hasFired && !replacedByStep },
            formOpening: formOpening,
            canDismiss: {
                presentedController?.presentedViewController == nil ||
                presentedController?.presentedViewController is GravityInAppHost
            }) { complete in
            guard let controller = presentedController, controller.presentingViewController != nil else {
                complete(false); return
            }
            controller.dismiss(animated: true) { complete(true) }
        }
        func dismiss() {
            presentation.close()
        }

        let fullScreenView = GravityFullScreenContent(
            formOpening: formOpening,
            content: content,
            campaign: campaign,
            impressionSession: impressionSession,
            onClickCallback: { onClickModel in
                guard presentation.isOpen else { return }
                self.onClickHandler(
                    onClickModel: onClickModel,
                    content: content,
                    campaign: campaign,
                    viewController: viewController,
                    impressionSession: impressionSession,
                    dismissForStep: { complete in
                        replacedByStep = true
                        presentation.close { closed in
                            if !closed { replacedByStep = false }
                            complete(closed)
                        }
                    },
                    formOpening: formOpening,
                    dismissCallback: dismiss
                )
            },
            item: item
        )

        let hostingController = FormHostingController(rootView: fullScreenView, opening: formOpening)
        hostingController.onExternalRemoval = { presentation.removedExternally() }
        presentedController = hostingController
        formOpening?.controller = hostingController
        formOpening?.presentation = presentation
        formOpening?.dismissForStep = { [weak presentation] complete in
            guard let presentation else { complete(false); return }
            replacedByStep = true
            presentation.close { closed in
                if !closed { replacedByStep = false }
                complete(closed)
            }
        }
        hostingController.modalPresentationStyle = .fullScreen

        viewController.present(hostingController, animated: formOpening?.transitionCover == nil)
    }

    @MainActor private func showModal(
        _ content: CampaignContent,
        _ campaign: Campaign,
        _ viewController: UIViewController,
        impressionSession: ModalImpressionSession,
        item: Item? = nil,
        formOpening: FormOpening? = nil
    ) {
        weak var presentedController: UIViewController?
        // The next step continues this showing: replacing the current step is not a close.
        var replacedByStep = false
        let presentation = registerInApp(content, campaign, impressionSession: impressionSession,
            shouldTrackClose: { impressionSession.hasFired && !replacedByStep },
            formOpening: formOpening,
            canDismiss: {
                presentedController?.presentedViewController == nil ||
                presentedController?.presentedViewController is GravityInAppHost
            }) { complete in
            guard let controller = presentedController, controller.presentingViewController != nil else {
                complete(false); return
            }
            controller.dismiss(animated: true) { complete(true) }
        }
        func dismiss() {
            presentation.close()
        }

        let modalView = GravityModalContent(
            formOpening: formOpening,
            content: content,
            campaign: campaign,
            impressionSession: impressionSession,
            onClickCallback: { onClickModel in
                guard presentation.isOpen else { return }
                self.onClickHandler(
                    onClickModel: onClickModel,
                    content: content,
                    campaign: campaign,
                    viewController: viewController,
                    impressionSession: impressionSession,
                    dismissForStep: { complete in
                        replacedByStep = true
                        presentation.close { closed in
                            if !closed { replacedByStep = false }
                            complete(closed)
                        }
                    },
                    formOpening: formOpening,
                    dismissCallback: dismiss
                )
            },
            onDismiss: dismiss,
            item: item
        )

        let hostingController = FormHostingController(rootView: modalView, opening: formOpening)
        hostingController.onExternalRemoval = { presentation.removedExternally() }
        presentedController = hostingController
        formOpening?.controller = hostingController
        formOpening?.presentation = presentation
        formOpening?.dismissForStep = { [weak presentation] complete in
            guard let presentation else { complete(false); return }
            replacedByStep = true
            presentation.close { closed in
                if !closed { replacedByStep = false }
                complete(closed)
            }
        }
        hostingController.modalPresentationStyle = .overFullScreen
        hostingController.modalTransitionStyle = .crossDissolve
        hostingController.view.backgroundColor = .clear

        viewController.present(hostingController, animated: formOpening?.transitionCover == nil)
    }

    @MainActor private func showBottomSheet(
        _ content: CampaignContent,
        _ campaign: Campaign,
        _ viewController: UIViewController,
        impressionSession: ModalImpressionSession,
        item: Item? = nil,
        formOpening: FormOpening? = nil
    ) {
        var requestClose: (() -> Void)?
        weak var presentedController: UIViewController?
        var animationFinished = false
        var pendingCompletion: ((Bool) -> Void)?
        var leavesLater = false
        // The next step continues this showing: replacing the current step is not a close.
        var replacedByStep = false
        let presentation = registerInApp(content, campaign, impressionSession: impressionSession,
            shouldTrackClose: { impressionSession.hasFired && !replacedByStep },
            formOpening: formOpening,
            canDismiss: {
                presentedController?.presentedViewController == nil ||
                presentedController?.presentedViewController is GravityInAppHost
            }) { complete in
            guard let controller = presentedController, controller.presentingViewController != nil else {
                complete(false); return
            }
            if !animationFinished, let close = requestClose {
                pendingCompletion = complete
                close()
            } else {
                controller.dismiss(animated: false) { complete(true) }
            }
        }

        func finishDismiss() {
            animationFinished = true
            // UIKit would dismiss an app screen presented meanwhile instead of this empty sheet:
            // the sheet reports its close now and leaves once uncovered.
            if let cover = presentedController?.presentedViewController, leavesLater || !(cover is GravityInAppHost) {
                if !replacedByStep, let complete = pendingCompletion {
                    pendingCompletion = nil
                    leavesLater = true
                    complete(true)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: finishDismiss)
                return
            }
            if leavesLater {
                presentedController?.dismiss(animated: false)
            } else if let complete = pendingCompletion {
                pendingCompletion = nil
                guard let controller = presentedController, controller.presentingViewController != nil else {
                    complete(false); return
                }
                controller.dismiss(animated: false) { complete(true) }
            } else {
                // Drag/backdrop dismissal has already finished the sheet animation.
                presentation.close()
            }
        }

        let fullScreenView = GravityBottomSheetContent(
            formOpening: formOpening,
            content: content,
            campaign: campaign,
            impressionSession: impressionSession,
            onBindClose: { requestClose = $0 },
            onClickCallback: { onClickModel in
                guard presentation.isOpen else { return }
                self.onClickHandler(
                    onClickModel: onClickModel,
                    content: content,
                    campaign: campaign,
                    viewController: viewController,
                    impressionSession: impressionSession,
                    dismissForStep: { complete in
                        replacedByStep = true
                        presentation.close { closed in
                            if !closed { replacedByStep = false }
                            complete(closed)
                        }
                    },
                    formOpening: formOpening,
                    dismissCallback: { presentation.close() }
                )
            },
            onDismiss: finishDismiss,
            item: item
        )

        let hostingController = FormHostingController(rootView: fullScreenView, opening: formOpening)
        hostingController.onExternalRemoval = { presentation.removedExternally() }
        presentedController = hostingController
        formOpening?.controller = hostingController
        formOpening?.presentation = presentation
        formOpening?.dismissForStep = { [weak presentation] complete in
            guard let presentation else { complete(false); return }
            replacedByStep = true
            presentation.close { closed in
                if !closed { replacedByStep = false }
                complete(closed)
            }
        }
        hostingController.modalPresentationStyle = .overFullScreen
        hostingController.view.backgroundColor = .clear

        viewController.present(hostingController, animated: false)
    }

    @MainActor private func showSnackbar(
        _ content: CampaignContent,
        _ campaign: Campaign,
        _ viewController: UIViewController,
        impressionSession: ModalImpressionSession,
        formOpening: FormOpening? = nil
    ) {
        let managesChildren = viewController is UINavigationController
            || viewController is UITabBarController
            || viewController is UISplitViewController
            || viewController is UIPageViewController
        weak var containerHostOwner: SnackbarContainerHostOwner?

        let template = content.templateSystemName
        if template == nil || template == TemplateSystemName.unknown { return }

        weak var weakHostingController:
            UIHostingController<GravitySnackbarContent>?

        let dismissalTimer = SnackbarTimer()
        var hasAppeared = false
        let presentation = registerInApp(content, campaign, impressionSession: impressionSession,
            shouldTrackClose: { hasAppeared }, formOpening: formOpening) { [weak dismissalTimer] complete in
            dismissalTimer?.cancel()
            guard let hostingController = weakHostingController,
                  hostingController.view.superview != nil else {
                containerHostOwner?.releaseHost()
                complete(false)
                return
            }
            defer { containerHostOwner?.releaseHost() }
            if hostingController.parent != nil { hostingController.willMove(toParent: nil) }
            hostingController.view.removeFromSuperview()
            if hostingController.parent != nil { hostingController.removeFromParent() }
            complete(true)
        }
        func dismiss() {
            presentation.close()
        }

        let snackbarView = GravitySnackbarContent(
            content: content,
            campaign: campaign,
            impressionSession: impressionSession,
            dismissalTimer: dismissalTimer,
            visibilityClock: presentationTiming.now,
            animateEntrance: formOpening?.transitionCover == nil,
            onImpression: { hasAppeared = true; formOpening?.appeared = true },
            onClickCallback: { [weak viewController] onClickModel in
                guard let viewController, presentation.isOpen else { return }
                self.onClickHandler(
                    onClickModel: onClickModel,
                    content: content,
                    campaign: campaign,
                    viewController: viewController,
                    impressionSession: impressionSession,
                    sourcePresentation: presentation,
                    closeTrackedOnDismiss: true,
                    formOpening: formOpening,
                    dismissCallback: dismiss
                )
            },
            onDismiss: dismiss,
            onExpire: { presentation.expire() },
            onContentSizeChange: {
                // iOS 14/15 do not automatically resize a host whose initially
                // empty SwiftUI content becomes visible.
                weakHostingController?.view.invalidateIntrinsicContentSize()
                weakHostingController?.view.superview?.setNeedsLayout()
            }
        )

        let hostingController = UIHostingController(rootView: snackbarView)
        if #available(iOS 16.0, *) {
            // Update Auto Layout after the initially empty SwiftUI view appears,
            // including when the target is the navigation controller itself.
            hostingController.sizingOptions = .intrinsicContentSize
        }
        weakHostingController = hostingController
        formOpening?.controller = hostingController
        formOpening?.presentation = presentation

        guard let view = viewController.view else { return }

        // Managed containers interpret addChild as a navigation, tab or page entry.
        // Ownership follows the container, rather than forming a presentation cycle.
        if managesChildren {
            let owner = SnackbarContainerHostOwner(host: hostingController,
                onRemoval: { presentation.removedExternally() })
            owner.attach(to: viewController)
            containerHostOwner = owner
        } else { viewController.addChild(hostingController) }
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        hostingController.view.backgroundColor = .clear
        view.addSubview(hostingController.view)

        // UIKit removes the bar constraint if its tab leaves the view hierarchy.
        // Keep the snackbar positioned while its original navigation bar is detached.
        let safeAreaTop = hostingController.view.topAnchor.constraint(
            equalTo: view.safeAreaLayoutGuide.topAnchor,
            constant: 8
        )
        safeAreaTop.priority = .defaultLow

        NSLayoutConstraint.activate([
            safeAreaTop,
            hostingController.view.leadingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.leadingAnchor,
                constant: 16
            ),
            hostingController.view.trailingAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.trailingAnchor,
                constant: -16
            ),
            hostingController.view.topAnchor.constraint(
                equalTo: SnackbarTopAnchor.anchor(for: viewController, in: view),
                constant: 8
            )
        ])

        if !managesChildren { hostingController.didMove(toParent: viewController) }
        formOpening?.transitionCover?.reveal(afterLayoutOf: hostingController.view)
    }

    internal func onClickHandler(
        onClickModel: OnClickModel,
        content: CampaignContent,
        campaign: Campaign,
        viewController: UIViewController,
        impressionSession: ModalImpressionSession? = nil,
        sourcePresentation: InAppPresentation? = nil,
        closeTrackedOnDismiss: Bool = false,
        dismissForStep: ((@escaping (Bool) -> Void) -> Void)? = nil,
        formOpening: FormOpening? = nil,
        pageContext: PageContext? = nil,
        trackingApiKey: String? = nil,
        dismissCallback: (() -> Void)? = nil
    ) {
        let stepDismiss = dismissForStep ?? formOpening?.dismissForStep
        let action = onClickModel.action
        if action == .submitForm {
            if content.deliveryMethod == .snackBar, onClickModel.formAction != nil {
                if onClickModel.closeOnClick { dismissCallback?() }
                return
            }
            guard let formOpening, [.modal, .bottomSheet, .fullScreen].contains(content.deliveryMethod),
                  let parsed = onClickModel.formAction else { return }
            Task { @MainActor in await self.submitForm(parsed, opening: formOpening) }
            return
        }
        if case .unknown = action, [.modal, .bottomSheet, .fullScreen].contains(content.deliveryMethod),
           formOpening?.session.blocksUnknownAction(elements: content.variables?.elements ?? []) == true {
            return
        }
        if case .unknown = action, ![.modal, .bottomSheet, .fullScreen].contains(content.deliveryMethod),
           formOpening?.session.hasFormElements == true,
           content.variables?.elements?.contains(where: { $0.formInput != nil || $0.onClick?.action == .submitForm }) == true {
            return
        }
        if formOpening?.isSilent == true { return }
        if let opening = formOpening, opening.session.hasFormElements, !opening.session.isOwnerCurrent {
            opening.silence(); _ = opening.session.finish(.invalidated)
            opening.presentation?.close()
            return
        }
        if let formOpening, formOpening.session.hasFormElements, formOpening.session.isFinished,
           action != .close && action != .cancel { return }
        // An obsolete window must remain dismissible, but may never show another old step.
        if action == .openStep, impressionSession?.isValid == false {
            dismissCallback?()
            return
        }
        let source = sourcePresentation ?? formOpening?.presentation
        let stepToken = action == .openStep ? source?.beginStep() : nil
        if action == .openStep, source != nil, stepToken == nil { return }
        var handedOff = false
        defer { if !handedOff, let stepToken { source?.endStep(stepToken) } }
        let transition: UUID?
        if action == .openStep, let formOpening {
            transition = formOpening.session.beginTransition(owner: formOpening.id, exclusive: true)
            if transition != nil { impressionSession?.beginTransfer() }
        } else { transition = nil }
        if action == .openStep, formOpening != nil, transition == nil { return }
        let tooltipTransition = action == .openStep && content.deliveryMethod == .tooltip
        if tooltipTransition { impressionSession?.beginTransfer() }
        let closeOnClick = onClickModel.closeOnClick
        func dismissRejectedStep(force: Bool = false) {
            if let source, let stepToken, !source.ownsStep(stepToken) { return }
            if closeOnClick || force { dismissCallback?() }
        }

        let tracksCloseOnDismiss = closeTrackedOnDismiss || formOpening?.session.hasFormElements == true || (dismissCallback != nil
            && [.modal, .bottomSheet, .fullScreen].contains(content.deliveryMethod))
        if !(tracksCloseOnDismiss && action == .close && content.variables?.onClose?.action == .close) {
            trackEngagementEvent(action, content.events, apiKey: trackingApiKey)
        }

        if action != .close && action != .openStep && closeOnClick {
            dismissCallback?()
        }

        switch action {
        case .copy:
            guard let textToCopy = onClickModel.copyData else { return }
            let pasteboard = UIPasteboard.general
            pasteboard.string = textToCopy

            callbackTrackingEvent(
                CopyEvent(
                    copiedValue: textToCopy,
                    content: content,
                    campaign: campaign
                )
            )

        case .close:
            if let opening = formOpening, opening.session.owns(opening.id) { _ = opening.session.finish(.explicitClose) }
            dismissCallback?()

        case .cancel:
            if let opening = formOpening, opening.session.owns(opening.id) { _ = opening.session.finish(.explicitClose) }
            dismissCallback?()

            callbackTrackingEvent(
                CancelEvent(content: content, campaign: campaign)
            )

        case .followUrl:
            guard let url = onClickModel.url else { return }
            let type = onClickModel.type ?? .browser

            callbackTrackingEvent(
                FollowUrlEvent(
                    url: url,
                    type: type,
                    content: content,
                    campaign: campaign
                )
            )

        case .followDeeplink:
            guard let deeplink = onClickModel.deeplink else { return }

            callbackTrackingEvent(
                FollowDeeplinkEvent(
                    deeplink: deeplink,
                    content: content,
                    campaign: campaign
                )
            )

        case .requestPush:
            let notificationCenter = UNUserNotificationCenter.current()
            notificationCenter.requestAuthorization(options: [
                .alert, .sound, .badge
            ]) {
                granted,
                error in
                DispatchQueue.main.async {
                    Self.finishPushAuthorization(granted: granted, register: {
                        UIApplication.shared.registerForRemoteNotifications()
                    }, openSettings: {
                        if let settingsUrl = URL(
                            string: UIApplication.openSettingsURLString
                        ) {
                            UIApplication.shared.open(settingsUrl)
                        }
                    })
                }
            }

            callbackTrackingEvent(
                RequestPushEvent(content: content, campaign: campaign)
            )

        case .openStep:
            guard let nextStep = onClickModel.step,
                let targetContent = campaign.payload.lazy.flatMap(\.contents).first(
                    where: { $0.step == nextStep }
                )
            else {
                if tooltipTransition { impressionSession?.endTransfer() }
                dismissRejectedStep()
                if let transition {
                    _ = formOpening?.session.completeTransition(transition, destination: nil)
                    impressionSession?.endTransfer()
                    if formOpening?.session.isFinished == true { self.presentationGate.closed(contentId: formOpening!.binding.contentId) }
                }
                return
            }

            let item: Item?
            if let itemId = onClickModel.itemId {
                item = content.items?.first(where: { $0.id == itemId })
            } else {
                item = nil
            }

            if isPresentationLocked {
                if tooltipTransition { impressionSession?.endTransfer() }
                dismissRejectedStep()
                if let transition {
                    _ = formOpening?.session.completeTransition(transition, destination: nil)
                    impressionSession?.endTransfer()
                    if formOpening?.session.isFinished == true { self.presentationGate.closed(contentId: formOpening!.binding.contentId) }
                }
                GravityLogger.i(
                    prefix: Self.TAG,
                    "Presentation is locked, skipped content for campaign \(campaign.payload.first?.campaignId ?? "unknown")"
                )
                return
            }

            let revision = presentationRevision.current
            handedOff = true
            Task { @MainActor in
                defer {
                    if let stepToken { source?.endStep(stepToken) }
                    if tooltipTransition { impressionSession?.endTransfer() }
                }
                func ownsSource() -> Bool {
                    guard let source, let stepToken else { return true }
                    return source.ownsStep(stepToken)
                }
                func rejectPresentation() {
                    // A presentation lock or rejected preparation cannot lock the close action.
                    dismissRejectedStep(force: impressionSession?.isValid == false)
                }
                let destination = UUID()
                var shown = false
                defer {
                    if let transition {
                        _ = formOpening?.session.completeTransition(transition, destination: shown ? destination : nil)
                        impressionSession?.endTransfer()
                        if formOpening?.session.isFinished == true { self.presentationGate.closed(contentId: formOpening!.binding.contentId) }
                    }
                }
                var interrupted = UIApplication.shared.applicationState != .active
                let observer = NotificationCenter.default.addObserver(
                    forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
                ) { _ in interrupted = true }
                defer { NotificationCenter.default.removeObserver(observer) }
                guard let prepared = await Self.resolvedContent(targetContent, campaign, preparation: self.inAppPreparation) else {
                    rejectPresentation()
                    return
                }
                // Unshowable targets follow the missing-step close rule for ordinary clicks.
                guard prepared.canRenderInApp() else {
                    rejectPresentation()
                    return
                }
                guard ownsSource() else { return }
                guard GravitySDK.instance === self, !Task.isCancelled,
                      self.presentationRevision.current == revision, !self.isPresentationLocked,
                      formOpening.map({ $0.session.owns($0.id) }) ?? true,
                      impressionSession?.isValid ?? true else { rejectPresentation(); return }

                if source?.isOpen != false, stepDismiss != nil || closeOnClick {
                    if let stepToken, let source, !source.beginStepRemoval(stepToken) { return }
                    if stepDismiss != nil, interrupted || UIApplication.shared.applicationState != .active {
                        rejectPresentation(); return
                    }
                    let dismissed = await withCheckedContinuation { continuation in
                        if let stepDismiss { stepDismiss { continuation.resume(returning: $0) } }
                        else if let source { source.close { continuation.resume(returning: $0) } }
                        else { dismissCallback?(); continuation.resume(returning: true) }
                    }
                    guard dismissed, ownsSource() else { return }
                }
                guard impressionSession?.isValid ?? true,
                      self.canPresent(viewController, revision: revision) else { rejectPresentation(); return }
                if stepDismiss != nil, interrupted || UIApplication.shared.applicationState != .active { return }
                shown = self.showBackendContent(
                    viewController, prepared, campaign, impressionSession: impressionSession, item: item,
                    pageContext: formOpening?.session.pageContext ?? pageContext,
                    formSession: transition == nil ? nil : formOpening?.session,
                    formOwner: transition == nil ? nil : destination, bindingContent: targetContent
                )
            }

        @unknown default:
            break
        }
    }

    @MainActor internal static func finishPushAuthorization(granted: Bool, register: () -> Void, openSettings: () -> Void) {
        register()
        if !granted {
            openSettings()
        }
    }

    private func trackEngagementEvent(_ action: Action, _ events: [Event]?, apiKey: String? = nil) {
        if case .unknown = action { return }
        guard let event = events?.first(where: { $0.type == action }) else {
            return
        }

        Task {
            do {
                if let apiKey { try await repository.trackEngagementEvent(urls: event.urls, apiKey: apiKey) }
                else { try await repository.trackEngagementEvent(urls: event.urls) }
            } catch {}
        }
    }

    private func callbackContent(_ response: GravityDataResponse<ContentResponse>) {
        guard let gravityContentCallback else { return }
        Task { await MainActor.run { gravityContentCallback(response) } }
    }

    internal func callbackTrackingEvent(_ event: TrackingEvent, isValid: @escaping () -> Bool = { true }) {
        Task {
            await MainActor.run {
                guard isValid() else { return }
                gravityEventCallback?(event)
            }
        }
    }

    @MainActor private func isViewControllerActive(_ viewController: UIViewController) -> Bool {
        viewController.view.window != nil
            && !viewController.isBeingDismissed
            && !viewController.isMovingFromParent
    }

    @MainActor private func isForegroundActive(_ viewController: UIViewController) -> Bool {
        guard let window = viewController.view.window else { return false }
        let activity = windowActivity(window)
        return activity.app && activity.scene
    }

    @MainActor private func getTopViewController() -> UIViewController? {
        guard
            let windowScene = UIApplication.shared.connectedScenes.first
                as? UIWindowScene,
            let rootViewController = windowScene.windows.first(where: {
                $0.isKeyWindow
            })?.rootViewController
        else {
            return nil
        }

        var topController = rootViewController
        while let presentedViewController = topController
            .presentedViewController
        {
            topController = presentedViewController
        }
        return topController
    }
    
    private func visitConfiguration() -> GravityRepository.VisitConfiguration {
        if isUninitializedPlaceholder, let current = Self._instance, current !== self {
            return current.visitConfiguration()
        }
        return repository.visitConfiguration(for: self)
    }

    /// The queue, generation, API key and section an event raised now is sent with. A reference
    /// to the SDK kept from before `initialize` sends with the current instance, as in 1.3.1,
    /// and opens no queue of its own.
    internal func eventSubmission() -> GravityRepository.EventSubmission {
        if isUninitializedPlaceholder, let current = Self._instance, current !== self {
            return current.eventSubmission()
        }
        let queue = offlineEventQueue
        return GravityRepository.EventSubmission(queue: queue, generation: queue.generationToken(),
                                                 apiKey: apiKey, section: section)
    }

    @discardableResult
    private func checkInitialized(_ caller: String = #function) -> Bool {
        guard Self.isInitialized else {
            GravityLogger.e(
                Self.TAG,
                "\(caller) called before GravitySDK.initialize() — call ignored",
                sendToBack: false
            )
            return false
        }
        return true
    }
}

/// Converts a campaign delay in milliseconds for Task.sleep. Missing, zero and
/// negative delays mean no wait; positive values saturate to the maximum supported
/// sleep (Int64.max ns). Older supported iOS runtimes return immediately for larger
/// nanosecond durations, so even nonoverflowing UInt64 values must be capped.
internal func campaignDelayNanoseconds(_ delayTime: Int?) -> UInt64? {
    guard let delayTime, delayTime > 0 else { return nil }
    let (nanoseconds, overflow) = UInt64(delayTime).multipliedReportingOverflow(by: 1_000_000)
    let cap = UInt64(Int64.max)
    return overflow ? cap : min(nanoseconds, cap)
}

extension GravitySDK {
    @MainActor private func finishFormOpeningRemoval(_ opening: FormOpening, shouldTrack: Bool) {
        guard opening.markDismissed() else { return }
        let transferring = opening.session.isTransferring(owner: opening.id)
        if shouldTrack && (!opening.session.hasFormElements || opening.appeared) && !opening.isSilent {
            contentEventService.sendContentClosed(opening.content, opening.campaign, releaseGate: !transferring)
        }
        if !transferring && !opening.isSilent { presentationGate.closed(contentId: opening.binding.contentId) }
        opening.session.sourceDismissed(owner: opening.id)
    }

    @MainActor internal func submitForm(_ action: FormAction, opening: FormOpening) async {
        let session = opening.session
        let accepted: FormSession.Submission? = presentationGate.scoped {
            guard GravitySDK.instance === self, session.owns(opening.id), opening.presentation?.isOpen == true,
                  opening.controller?.viewIfLoaded?.window != nil,
                  let submission = session.beginSubmission(action: action,
                    elements: opening.content.variables?.elements ?? [], variation: opening.variation) else { return nil }
            let eventSubmission = self.eventSubmission()
            let lifetime = eventSubmission.queue.identityLifetime.snapshot()
            let context = session.pageContext
            let raisedAt = Date()
            // Keep the submitter and options aligned with the captured queue lifetime,
            // before the task hop can interleave with an identity change.
            let config = SdkConfiguration.shared.snapshot
            let customUser = _user
            let identity = repository.sessionManager.snapshot(customUser: customUser)
            formEventSchedule {
                _ = await self.repository.event(events: [submission.event], raisedAt: raisedAt, pageContext: context,
                    options: config.options, customerUser: customUser, identityGeneration: identity.generation,
                    raisedIdentity: identity,
                    submission: eventSubmission, queueIdentity: lifetime)
            }
            if let urls = opening.content.events?.first(where: { $0.type == .submitForm })?.urls {
                Task { try? await self.repository.trackEngagementEvent(urls: urls, apiKey: self.apiKey) }
            }
            return submission
        }
        guard let accepted else { return }
        await session.executeEffects(accepted) { effect in
            switch effect.kind {
            case .none: break
            case .openStep:
                if let step = effect.step { await self.replaceFormStep(step, from: opening) }
            case .close, .openURL, .openDeeplink:
                guard session.owns(opening.id), session.finish(.submitted) else { return }
                await self.closeFormOpening(opening)
                guard session.isOwnerCurrent, GravitySDK.instance === self else { return }
                switch effect.kind {
                case .openURL:
                    if let url = effect.url { self.callbackTrackingEvent(FollowUrlEvent(url: url, type: effect.urlType,
                        content: opening.content, campaign: opening.campaign)) }
                case .openDeeplink:
                    if let url = effect.deeplink { self.callbackTrackingEvent(FollowDeeplinkEvent(deeplink: url,
                        content: opening.content, campaign: opening.campaign)) }
                default: break
                }
            }
        }
    }

    @MainActor private func closeFormOpening(_ opening: FormOpening) async {
        opening.controller?.view.endEditing(true)
        await withCheckedContinuation { continuation in
            guard let presentation = opening.presentation else { continuation.resume(); return }
            presentation.close { _ in continuation.resume() }
        }
    }

    @MainActor private func replaceFormStep(_ step: Int, from source: FormOpening) async {
        let session = source.session
        guard session.owns(source.id), let host = source.host,
              !host.isBeingDismissed, !host.isMovingFromParent,
              let controller = source.controller, let sourceWindow = controller.viewIfLoaded?.window, !controller.isBeingDismissed,
              controller.presentingViewController != nil else { return }
        func hostIsUsable() -> Bool {
            if source.content.deliveryMethod != .fullScreen { return host.viewIfLoaded?.window != nil }
            // UIKit removes a full-screen source's host view from the window,
            // so require its selected/top container path to reach that window.
            guard let root = sourceWindow.rootViewController else { return false }
            var ancestor: UIViewController? = host
            while let current = ancestor {
                if current === root { return true }
                if let tabs = current.parent as? UITabBarController,
                   tabs.selectedViewController !== current { return false }
                if let navigation = current.parent as? UINavigationController,
                   navigation.topViewController !== current { return false }
                ancestor = current.parent ?? current.presentingViewController
            }
            return false
        }
        guard hostIsUsable() else { return }
        let matches = source.campaign.payload.flatMap(\.contents).filter { $0.step == step }
        if matches.count > 1 { GravityLogger.i(prefix: "Form", "Multiple form step targets; using first") }
        guard let target = matches.first, [.modal, .bottomSheet, .fullScreen, .snackBar].contains(target.deliveryMethod),
              let transition = session.beginTransition(owner: source.id, exclusive: true) else { return }
        var transferred = false
        defer { if !transferred { _ = session.completeTransition(transition, destination: nil) } }
        guard let prepared = await Self.resolvedContent(target, source.campaign, preparation: inAppPreparation),
              prepared.deliveryMethod == target.deliveryMethod, prepared.canRenderInApp(),
              session.owns(source.id), GravitySDK.instance === self,
              controller.viewIfLoaded?.window === sourceWindow, !host.isBeingDismissed, !host.isMovingFromParent,
              hostIsUsable(),
              !controller.isBeingDismissed, controller.presentingViewController != nil, controller.presentedViewController == nil,
              source.presentation?.isOpen == true else { return }
        // A lock-only revision does not invalidate this new form-effect path.
        // The source is removed without a close event only after preparation wins.
        source.impression?.beginTransfer()
        guard let cover = FormTransitionCover(source: controller.view, completion: { source.impression?.endTransfer() }) else {
            source.impression?.endTransfer()
            return
        }
        defer { if !transferred { cover.finish() } }
        source.silence()
        controller.view.endEditing(true)
        await withCheckedContinuation { continuation in
            controller.dismiss(animated: false) { continuation.resume() }
        }
        guard session.owns(source.id), GravitySDK.instance === self, host.viewIfLoaded?.window != nil,
              !host.isBeingDismissed, !host.isMovingFromParent else {
            GravityLogger.i(prefix: "Form", "Warning: form step interrupted after source removal; destination host is no longer available")
            return
        }
        let destination = UUID()
        transferred = showBackendContent(host, prepared, source.campaign,
            impressionSession: source.impression, pageContext: session.pageContext,
            formSession: session, formOwner: destination, bindingContent: target, formTransitionCover: cover)
        if !transferred {
            GravityLogger.i(prefix: "Form", "Warning: form step destination rejected after source removal")
        }
        _ = session.completeTransition(transition, destination: transferred ? destination : nil)
        if transferred {
            session.acceptSubmission(destinationElements: prepared.deliveryMethod == .snackBar ? nil : prepared.variables?.elements ?? [])
        }
    }
}

/// Keeps asynchronous anchor work from extending the host controller's lifetime.
@MainActor internal final class WeakAnchorHost {
    weak var viewController: UIViewController?
    private weak var screenController: UIViewController?
    init(_ viewController: UIViewController) {
        self.viewController = viewController
        self.screenController = Self.selectedScreen(viewController)
    }
    private static func selectedScreen(_ controller: UIViewController) -> UIViewController {
        if let nav = controller as? UINavigationController, let visible = nav.visibleViewController { return selectedScreen(visible) }
        if let tabs = controller as? UITabBarController, let selected = tabs.selectedViewController { return selectedScreen(selected) }
        return controller
    }
    var isCurrent: Bool {
        guard let controller = viewController, let screenController,
              Self.selectedScreen(controller) === screenController,
              controller.viewIfLoaded?.window != nil, !controller.isBeingDismissed,
              !controller.isMovingFromParent else { return false }
        var child = controller
        while let parent = child.parent {
            if let nav = parent as? UINavigationController, nav.visibleViewController !== child { return false }
            if let tabs = parent as? UITabBarController, tabs.selectedViewController !== child { return false }
            if parent.presentedViewController != nil { return false }
            child = parent
        }
        return controller.presentedViewController == nil && screenController.presentedViewController == nil
    }
}
