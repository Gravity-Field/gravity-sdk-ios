import Foundation
import CryptoKit
import SwiftUI
import UIKit

public typealias ProductFilter = (Slot) -> Bool
public typealias GravityEventCallback = (TrackingEvent) -> Void
public typealias GravityLogListener = @Sendable (LogLevel, String) -> Void


public class GravitySDK {
    internal let apiKey: String
    internal let section: String
    private let gravityEventCallback: GravityEventCallback?
    internal let productViewBuilder: ProductViewBuilder?
    internal let productFilter: ProductFilter?
    internal let customFont: UIFont?
    private let inAppPreparation: InAppPreparation?
    private let presentationRevision = PresentationRevision()
    private let inAppPresentations = InAppPresentationRegistry()

    internal init(
        apiKey: String,
        section: String,
        gravityEventCallback: GravityEventCallback?,
        productViewBuilder: ProductViewBuilder?,
        productFilter: ProductFilter?,
        uiSettings: UISettings?,
        inAppPreparation: InAppPreparation? = nil,
        visibleImpressionStore: VisibleImpressionStore? = nil
    ) {
        self.apiKey = apiKey
        self.section = section
        let store = visibleImpressionStore ?? Self.impressionStore(apiKey: apiKey, section: section)
        let gate = InAppPresentationGate()
        self.presentationGate = gate
        self.visibleImpressionDelivery = VisibleImpressionDelivery(
            send: { try await GravityRepository.instance.trackEngagementEvent(urls: [$0], apiKey: apiKey) },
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
        return GravitySDK(
            apiKey: "",
            section: "",
            gravityEventCallback: nil,
            productViewBuilder: nil,
            productFilter: nil,
            uiSettings: nil
        )
    }()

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

    internal static func initialize(_ next: GravitySDK, logLevel: LogLevel = .error) {
        GravityLogger.configure(logLevel)
        let previous = _instance
        previous?.presentationGate.reset()
        _instance = next
        let predecessor = deliveryTransition
        deliveryTransition = Task {
            // Serialize rapid A → B → C reinitializations, even before B has started.
            await predecessor?.value
            if let previous { await previous.visibleImpressionDelivery.stop() }
            await next.visibleImpressionDelivery.start()
        }
    }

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
        -> (InAppPresentationGate.Request, User?, UInt64) {
        presentationGate.scoped {
            if newScreen { presentationRevision.invalidate() }
            return (presentationGate.beginRequest(location: pageContext.location, newScreen: newScreen),
                    _user, presentationRevision.current)
        }
    }
    private var options = Options()

    /// Request options for SDK modules that send their own requests, such as assistant analytics.
    internal var currentOptions: Options { options }

    private var contentSettings = ContentSettings()
    internal var logListener: GravityLogListener?
    internal var proxyUrl: String?
    internal var notificationPermissionStatus = NotificationPermissionStatus
        .unknown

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

    /// Lock held while the assistant is open; independent of the app's `lockPresentation()`.
    private var _lockPresentationByAssistant = false
    private var lockPresentationByAssistant: Bool {
        get {
            presentationLock.lock()
            defer { presentationLock.unlock() }
            return _lockPresentationByAssistant
        }
        set {
            presentationLock.lock()
            defer { presentationLock.unlock() }
            _lockPresentationByAssistant = newValue
        }
    }

    @MainActor private var assistantPresentation: AssistantHostingController<GravityAssistantContent>?
    private let assistantController = AssistantController()

    private let repository = GravityRepository.instance
    private let contentEventService = ContentEventService.instance
    private let productEventService = ProductEventService.instance

    public func setOptions(
        options: Options?,
        contentSettings: ContentSettings?,
        proxyUrl: String?
    ) {
        guard checkInitialized() else { return }

        self.options = options ?? Options()
        self.contentSettings = contentSettings ?? ContentSettings()
        self.proxyUrl = proxyUrl
    }

    public func setUser(userId: String, sessionId: String) {
        guard checkInitialized() else { return }

        let changed: Bool = presentationGate.scoped {
            let changed = _user?.custom != userId || _user?.ses != sessionId
            if changed {
                presentationGate.reset()
                presentationRevision.invalidate()
            }
            _user = User(custom: userId, ses: sessionId)
            return changed
        }

        guard changed else { return }

        // Synchronous on the main thread: a queued reset would cancel a prepareAssistant started right after setUser.
        if Thread.isMainThread {
            MainActor.assumeIsolated { resetAssistantForNewUser() }
        } else {
            Task { @MainActor in resetAssistantForNewUser() }
        }
    }

    /// Closes the chat before the reset: close analytics needs the dialog context that reset() erases.
    @MainActor
    private func resetAssistantForNewUser() {
        closeAssistant()
        assistantController.reset()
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
        guard checkInitialized() else { return }

        let (request, requestUser, revision) = automaticRequest(pageContext, newScreen: true)
        Task {
            do {
                guard
                    let campaignIdsResponse = await repository.visit(
                        pageContext: pageContext,
                        options: options,
                        customerUser: requestUser
                    )
                else { return }
                try await handleCampaignIdsResponse(
                    campaignIdsResponse,
                    pageContext,
                    viewController,
                    request: request,
                    requestUser: requestUser,
                    revision: revision
                )
            } catch {
                GravityLogger.e(Self.TAG, "trackView error:  \(error)")
            }
        }
    }

    public func triggerEvent(
        events: [TriggerEvent],
        pageContext: PageContext,
        viewController: UIViewController? = nil
    ) {
        guard checkInitialized() else { return }
        // The event happened now; events without their own eventTime are sent with it
        let raisedAt = Date()

        let (request, requestUser, revision) = automaticRequest(pageContext, newScreen: false)
        Task {
            do {
                guard
                    let campaignIdsResponse = await repository.event(
                        events: events,
                        raisedAt: raisedAt,
                        pageContext: pageContext,
                        options: options,
                        customerUser: requestUser
                    )
                else { return }
                try await handleCampaignIdsResponse(
                    campaignIdsResponse,
                    pageContext,
                    viewController,
                    request: request,
                    requestUser: requestUser,
                    revision: revision
                )
            } catch {
                GravityLogger.e(Self.TAG, "triggerEvent error:  \(error)")
            }
        }
    }

    public func getContentBySelector(
        selector: String,
        pageContext: PageContext
    ) async -> ContentResponse? {
        await getContentBySelectorWithDetails(selector: selector, pageContext: pageContext)?.data
    }

    /// Same as `getContentBySelector`, plus the raw JSON of the same response,
    /// for rendering the content yourself. Does not show anything.
    public func getContentBySelectorWithDetails(
        selector: String,
        pageContext: PageContext
    ) async -> GravityDataResponse<ContentResponse>? {
        guard checkInitialized() else { return nil }

        guard
            let response = await repository.chooseBySelectorWithDetails(
                selector: selector,
                options: options,
                contentSettings: contentSettings,
                customerUser: user,
                pageContext: pageContext
            )
        else { return nil }

        await sendContentLoaded(response.data)
        return response
    }

    public func getContentByGroupSelector(
        groupSelector: String,
        pageContext: PageContext
    ) async -> ContentResponse? {
        guard checkInitialized() else { return nil }

        guard
            let response = await repository.chooseByGroup(
                group: groupSelector,
                options: options,
                contentSettings: contentSettings,
                customerUser: user,
                pageContext: pageContext
            )
        else { return nil }

        await sendContentLoaded(response)

        return response
    }

    private func handleCampaignIdsResponse(
        _ response: CampaignIdsResponse,
        _ pageContext: PageContext,
        _ viewController: UIViewController? = nil,
        request: InAppPresentationGate.Request,
        requestUser: User?,
        revision: UInt64
    ) async throws {
        guard presentationGate.isCurrent(request), !response.campaigns.isEmpty else { return }
        if let store = visibleImpressionDelivery.store, !(await store.waitUntilLoaded()) {
            try Task.checkCancellation()
            GravityLogger.e(Self.TAG, "WRIMP restore timed out; automatic presentation request ended without a protection decision", sendToBack: false)
            return
        }
        try Task.checkCancellation()
        guard presentationGate.isCurrent(request) else { return }
        let targetViewController: UIViewController?
        if let viewController {
            targetViewController = viewController
        } else {
            targetViewController = await self.getTopViewController()
        }
        guard let targetViewController = targetViewController else {
            return
        }

        let sortedByPriority = response.campaigns.sorted {
            $0.priority ?? 0 > $1.priority ?? 0
        }

        for campaignId in sortedByPriority {
            guard presentationGate.isCurrent(request) else { return }
            guard let reservation = presentationGate.reserve(campaignId: campaignId.campaignId, request: request) else { continue }
            var shown = false
            defer { if !shown { presentationGate.cancel(reservation) } }
            guard
                let result = await getContentByCampaignId(
                    campaignId.campaignId,
                    pageContext,
                    requestUser: requestUser
                )
            else { continue }

            guard let campaign = result.data.first,
                let payload = campaign.payload.first
            else {
                continue
            }

            let sortedContents = payload.contents.sorted { lhs, rhs in
                switch (lhs.step, rhs.step) {
                case let (lStep?, rStep?): return lStep < rStep
                case (nil, nil): return false
                case (nil, _): return true
                case (_, nil): return false
                }
            }
            guard let content = sortedContents.first else {
                continue
            }

            guard let elements = content.variables?.elements,
                !elements.isEmpty
            else {
                return
            }

            if let delayTime = campaignId.delayTime {
                try await Task.sleep(
                    nanoseconds: UInt64(delayTime) * 1_000_000
                )
            }

            guard await isViewControllerActive(targetViewController) else {
                return
            }

            if isPresentationLocked || lockPresentationByAssistant {
                GravityLogger.i(
                    prefix: Self.TAG,
                    "Presentation is locked, skipped content for campaign \(campaignId.campaignId)"
                )
                return
            }

            try Task.checkCancellation()
            shown = await prepareAndShowBackendContent(
                targetViewController, content, campaign, revision: revision,
                reservation: reservation, contentIds: payload.contents.map { $0.contentId }
            )
            if shown { return }
        }
    }

    @MainActor private func prepareAndShowBackendContent(
        _ viewController: UIViewController,
        _ content: CampaignContent,
        _ campaign: Campaign,
        revision: UInt64,
        reservation: InAppPresentationGate.Reservation? = nil,
        contentIds: [String] = [],
        impressionSession: ModalImpressionSession? = nil,
        item: Item? = nil
    ) async -> Bool {
        guard canPresent(viewController, revision: revision) else { return false }

        guard let prepared = await Self.resolvedContent(content, campaign, preparation: inAppPreparation) else {
            GravityLogger.i(prefix: Self.TAG, "In-app preparation skipped content \(content.contentId)")
            return false
        }

        // Revalidate on the UI actor immediately before presenting, after the asynchronous work.
        guard canPresent(viewController, revision: revision) else { return false }
        if let reservation {
            guard !viewController.isBeingPresented,
                  prepared.deliveryMethod == .snackBar || viewController.presentedViewController == nil else { return false }
            return presentationGate.present(reservation, contentIds: contentIds) {
                self.showBackendContent(viewController, prepared, campaign, impressionSession: impressionSession, item: item)
            }
        }
        return showBackendContent(viewController, prepared, campaign, impressionSession: impressionSession, item: item)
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
            active: isViewControllerActive(viewController),
            locked: isPresentationLocked || lockPresentationByAssistant,
            cancelled: Task.isCancelled)
    }

    @MainActor
    public func setAssistantProductBlockBuilder(_ builder: AssistantProductBlockBuilder) {
        guard checkInitialized() else { return }

        assistantController.productBlockBuilder = builder
    }

    @MainActor
    public func setAssistantActionHandler(_ handler: AssistantActionHandler) {
        guard checkInitialized() else { return }

        assistantController.actionHandler = handler
    }

    /// Loads the assistant start screen for the given page.
    /// Show the assistant entry point only after this returns `.ready`.
    /// The product block builder and the action handler must be registered beforehand.
    @MainActor
    public func prepareAssistant(
        assistantSelector: String,
        pageContext: PageContext,
        timeoutMillis: Int64 = 10_000
    ) async -> AssistantPrepareResult {
        guard checkInitialized() else {
            return .failure(AssistantError(
                code: .invalidConfiguration,
                message: "GravitySDK is not initialized"
            ))
        }

        return await assistantController.prepare(
            assistantSelector: assistantSelector,
            pageContext: pageContext,
            timeoutMillis: timeoutMillis,
            options: options,
            contentSettings: contentSettings,
            customerUser: user
        )
    }

    @MainActor
    @discardableResult
    public func openAssistant(viewController: UIViewController? = nil) -> AssistantOpenResult {
        guard checkInitialized() else { return .invalidPresenter }

        if lockPresentationByAssistant {
            GravityLogger.i(prefix: Self.TAG, "Assistant is already presented")
            return .alreadyOpen
        }

        if assistantController.config == nil && assistantController.dialogState.items.isEmpty {
            GravityLogger.i(prefix: Self.TAG, "Assistant is not prepared")
            return .notReady
        }

        guard let presenter = viewController ?? getTopViewController(),
              isViewControllerActive(presenter),
              presenter.presentedViewController == nil
        else {
            return .invalidPresenter
        }

        let hosting = AssistantHostingController(
            rootView: GravityAssistantContent(
                controller: assistantController,
                onClose: { [weak self] in self?.closeAssistant() }
            )
        )
        hosting.modalPresentationStyle = .fullScreen

        hosting.onDismissed = { [weak self] in
            guard let self else { return }

            // The presenter may be dismissed with the chat still open; without unlocking here,
            // neither the assistant nor campaigns would ever be shown again.
            if self.assistantPresentation === hosting {
                self.assistantPresentation = nil
                self.lockPresentationByAssistant = false
                GravityLogger.i(prefix: Self.TAG, "Assistant overlay detached, presentation unlocked")
            }

            self.assistantController.onAssistantClosed()
        }

        assistantPresentation = hosting
        lockPresentationByAssistant = true
        presenter.present(hosting, animated: true)

        assistantController.onAssistantOpened()

        return .opened
    }

    /// Dismisses the assistant chat if it is open.
    @MainActor
    public func closeAssistant() {
        closeAssistant(completion: nil)
    }

    @MainActor
    private func closeAssistant(completion: (() -> Void)?) {
        guard let hosting = assistantPresentation else {
            completion?()
            return
        }

        assistantPresentation = nil

        // Track the close now, not in the dismiss completion: a following reset() would erase the dialog context.
        hosting.onDismissed = { [weak self] in self?.releaseAssistantLock() }
        hosting.dismiss(animated: true) { [weak self] in
            self?.releaseAssistantLock()
            completion?()
        }
        assistantController.onAssistantClosed()
    }

    /// Releases the assistant lock once the closed chat is fully dismissed, unless a new chat is already presented.
    @MainActor
    private func releaseAssistantLock() {
        guard assistantPresentation == nil else { return }
        lockPresentationByAssistant = false
    }

    /// Reports an impression or tap on an assistant product card. A tap may close the chat
    /// and pass the resulting action to `AssistantActionHandler`. Stale product references are rejected.
    @MainActor
    @discardableResult
    public func performAssistantProductAction(
        product: AssistantProductRef,
        action: AssistantProductAction
    ) -> AssistantInteractionResult {
        guard checkInitialized() else { return .notActionable }

        let plan = assistantController.planProductAction(product, action)
        guard let assistantAction = plan.action else { return plan.result }

        let handler = assistantController.actionHandler

        if plan.closeChat {
            closeAssistant { handler?.handle(assistantAction) }
        } else {
            handler?.handle(assistantAction)
        }

        return plan.result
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
    /// after dismissal; false means no matching presentation was available. Inline widgets are unaffected.
    public func dismissInApp(contentId: String, completion: @escaping (Bool) -> Void = { _ in }) {
        guard checkInitialized() else {
            Task { @MainActor in completion(false) }
            return
        }
        Task { @MainActor in
            self.inAppPresentations.dismiss(contentId: contentId, completion: completion)
        }
    }

    @MainActor private func registerInApp(
        _ content: CampaignContent, _ campaign: Campaign,
        impressionSession: ModalImpressionSession? = nil,
        performDismiss: @escaping (@escaping (Bool) -> Void) -> Void
    ) -> InAppPresentation {
        weak var registered: InAppPresentation?
        let presentation = InAppPresentation(willClose: {
            impressionSession?.explicitClose()
        }, performDismiss: performDismiss) { [weak self] success in
            guard let self = self else { return }
            self.inAppPresentations.remove(registered, contentId: content.contentId)
            if success { self.contentEventService.sendContentClosed(content, campaign) }
        }
        registered = presentation
        inAppPresentations.register(presentation, contentId: content.contentId)
        return presentation
    }

    public func getContentByCampaignId(
        _ campaignId: String,
        _ pageContext: PageContext
    ) async -> ContentResponse? {
        await getContentByCampaignIdWithDetails(campaignId, pageContext)?.data
    }

    /// Same as `getContentByCampaignId`, plus the raw JSON of the same response,
    /// for rendering the content yourself. Does not show anything.
    public func getContentByCampaignIdWithDetails(
        _ campaignId: String,
        _ pageContext: PageContext
    ) async -> GravityDataResponse<ContentResponse>? {
        await getContentByCampaignIdWithDetails(campaignId, pageContext, requestUser: user)
    }

    private func getContentByCampaignId(
        _ campaignId: String,
        _ pageContext: PageContext,
        requestUser: User?
    ) async -> ContentResponse? {
        await getContentByCampaignIdWithDetails(campaignId, pageContext, requestUser: requestUser)?.data
    }

    private func getContentByCampaignIdWithDetails(
        _ campaignId: String,
        _ pageContext: PageContext,
        requestUser: User?
    ) async -> GravityDataResponse<ContentResponse>? {
        guard checkInitialized() else { return nil }

        guard
            let response = await repository.chooseByCampaignIdWithDetails(
                campaignId: campaignId,
                options: options,
                contentSettings: contentSettings,
                customerUser: requestUser,
                pageContext: pageContext
            )
        else { return nil }

        await sendContentLoaded(response.data)
        return response
    }

    private func sendContentLoaded(_ response: ContentResponse) async {
        await withTaskGroup(of: Void.self) { group in
            for campaign in response.data {
                for payload in campaign.payload {
                    for content in payload.contents {
                        group.addTask {
                            self.contentEventService.sendContentLoaded(
                                content,
                                campaign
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
        item: Item? = nil
    ) -> Bool {
        let opening = impressionSession ?? makeModalImpressionSession(content, campaign)
        switch content.deliveryMethod {
        case .fullScreen: showFullScreen(content, campaign, viewController, impressionSession: opening, item: item)
        case .modal: showModal(content, campaign, viewController, impressionSession: opening, item: item)
        case .bottomSheet: showBottomSheet(content, campaign, viewController, impressionSession: opening, item: item)
        case .snackBar:
            guard let template = content.templateSystemName, template != .unknown else { return false }
            showSnackbar(content, campaign, viewController)
        case .inline, .unknown: return false
        }
        return true
    }

    @MainActor internal func makeModalImpressionSession(
        _ content: CampaignContent, _ campaign: Campaign
    ) -> ModalImpressionSession {
        let scope = presentationGate.scoped { impressionScope }
        let openingId = UUID()
        return ModalImpressionSession(confirm: { [self] in
            contentEventService.sendModalVisibleImpression(content, campaign, sdk: self,
                openingId: openingId, scope: scope)
        }, release: { [weak self] in self?.presentationGate.closed(contentId: content.contentId) })
    }

    @MainActor private func showFullScreen(
        _ content: CampaignContent,
        _ campaign: Campaign,
        _ viewController: UIViewController,
        impressionSession: ModalImpressionSession,
        item: Item? = nil
    ) {
        weak var presentedController: UIViewController?
        let presentation = registerInApp(content, campaign, impressionSession: impressionSession) { complete in
            guard let controller = presentedController, controller.presentingViewController != nil else {
                complete(false); return
            }
            controller.dismiss(animated: true) { complete(true) }
        }
        func dismiss() {
            presentation.close()
        }

        let fullScreenView = GravityFullScreenContent(
            content: content,
            campaign: campaign,
            impressionSession: impressionSession,
            onClickCallback: { onClickModel in
                self.onClickHandler(
                    onClickModel: onClickModel,
                    content: content,
                    campaign: campaign,
                    viewController: viewController,
                    impressionSession: impressionSession,
                    dismissCallback: dismiss
                )
            },
            item: item
        )

        let hostingController = UIHostingController(rootView: fullScreenView)
        presentedController = hostingController
        hostingController.modalPresentationStyle = .fullScreen

        viewController.present(hostingController, animated: true)
    }

    @MainActor private func showModal(
        _ content: CampaignContent,
        _ campaign: Campaign,
        _ viewController: UIViewController,
        impressionSession: ModalImpressionSession,
        item: Item? = nil
    ) {
        weak var presentedController: UIViewController?
        let presentation = registerInApp(content, campaign, impressionSession: impressionSession) { complete in
            guard let controller = presentedController, controller.presentingViewController != nil else {
                complete(false); return
            }
            controller.dismiss(animated: true) { complete(true) }
        }
        func dismiss() {
            presentation.close()
        }

        let modalView = GravityModalContent(
            content: content,
            campaign: campaign,
            impressionSession: impressionSession,
            onClickCallback: { onClickModel in
                self.onClickHandler(
                    onClickModel: onClickModel,
                    content: content,
                    campaign: campaign,
                    viewController: viewController,
                    impressionSession: impressionSession,
                    dismissCallback: dismiss
                )
            },
            onDismiss: dismiss,
            item: item
        )

        let hostingController = UIHostingController(rootView: modalView)
        presentedController = hostingController
        hostingController.modalPresentationStyle = .overFullScreen
        hostingController.modalTransitionStyle = .crossDissolve
        hostingController.view.backgroundColor = .clear

        viewController.present(hostingController, animated: true)
    }

    @MainActor private func showBottomSheet(
        _ content: CampaignContent,
        _ campaign: Campaign,
        _ viewController: UIViewController,
        impressionSession: ModalImpressionSession,
        item: Item? = nil
    ) {
        var requestClose: (() -> Void)?
        weak var presentedController: UIViewController?
        var animationFinished = false
        var pendingCompletion: ((Bool) -> Void)?
        let presentation = registerInApp(content, campaign, impressionSession: impressionSession) { complete in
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
            if let complete = pendingCompletion {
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
            content: content,
            campaign: campaign,
            impressionSession: impressionSession,
            onBindClose: { requestClose = $0 },
            onClickCallback: { onClickModel in
                self.onClickHandler(
                    onClickModel: onClickModel,
                    content: content,
                    campaign: campaign,
                    viewController: viewController,
                    impressionSession: impressionSession,
                    dismissCallback: { presentation.close() }
                )
            },
            onDismiss: finishDismiss,
            item: item
        )

        let hostingController = UIHostingController(rootView: fullScreenView)
        presentedController = hostingController
        hostingController.modalPresentationStyle = .overFullScreen
        hostingController.view.backgroundColor = .clear

        viewController.present(hostingController, animated: false)
    }

    @MainActor private func showSnackbar(
        _ content: CampaignContent,
        _ campaign: Campaign,
        _ viewController: UIViewController
    ) {
        let template = content.templateSystemName
        if template == nil || template == TemplateSystemName.unknown { return }

        weak var weakHostingController:
            UIHostingController<GravitySnackbarContent>?

        let presentation = registerInApp(content, campaign) { complete in
            guard let hostingController = weakHostingController,
                  hostingController.view.superview != nil else { complete(false); return }
            hostingController.willMove(toParent: nil)
            hostingController.view.removeFromSuperview()
            hostingController.removeFromParent()
            complete(true)
        }
        func dismiss() {
            presentation.close()
        }

        let snackbarView = GravitySnackbarContent(
            content: content,
            campaign: campaign,
            onClickCallback: { onClickModel in
                self.onClickHandler(
                    onClickModel: onClickModel,
                    content: content,
                    campaign: campaign,
                    viewController: viewController,
                    dismissCallback: dismiss
                )
            },
            onDismiss: dismiss
        )

        let hostingController = UIHostingController(rootView: snackbarView)
        weakHostingController = hostingController

        guard let view = viewController.view else { return }

        viewController.addChild(hostingController)
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        hostingController.view.backgroundColor = .clear
        view.addSubview(hostingController.view)

        NSLayoutConstraint.activate([
            hostingController.view.leftAnchor.constraint(
                equalTo: view.leftAnchor,
                constant: 16
            ),
            hostingController.view.rightAnchor.constraint(
                equalTo: view.rightAnchor,
                constant: -16
            ),
            hostingController.view.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor,
                constant: -24
            )
        ])

        hostingController.didMove(toParent: viewController)
    }

    internal func onClickHandler(
        onClickModel: OnClickModel,
        content: CampaignContent,
        campaign: Campaign,
        viewController: UIViewController,
        impressionSession: ModalImpressionSession? = nil,
        dismissCallback: (() -> Void)? = nil
    ) {
        let action = onClickModel.action
        let closeOnClick = onClickModel.closeOnClick

        trackEngagementEvent(action, content.events)

        if action != .close && closeOnClick {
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
            dismissCallback?()

        case .cancel:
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
                    if !granted {
                        UIApplication.shared.registerForRemoteNotifications()

                        if let settingsUrl = URL(
                            string: UIApplication.openSettingsURLString
                        ) {
                            UIApplication.shared.open(settingsUrl)
                        }
                    }
                }
            }

            callbackTrackingEvent(
                RequestPushEvent(content: content, campaign: campaign)
            )

        case .openStep:
            guard let nextStep = onClickModel.step,
                let targetContent = campaign.payload.first?.contents.first(
                    where: { $0.step == nextStep }
                )
            else { return }

            let item: Item?
            if let itemId = onClickModel.itemId {
                item = content.items?.first(where: { $0.id == itemId })
            } else {
                item = nil
            }

            if isPresentationLocked || lockPresentationByAssistant {
                GravityLogger.i(
                    prefix: Self.TAG,
                    "Presentation is locked, skipped content for campaign \(campaign.payload.first?.campaignId ?? "unknown")"
                )
                return
            }

            let revision = presentationRevision.current
            Task { @MainActor in
                await self.prepareAndShowBackendContent(
                    viewController,
                    targetContent,
                    campaign,
                    revision: revision,
                    impressionSession: impressionSession,
                    item: item
                )
            }

        @unknown default:
            break
        }
    }

    private func trackEngagementEvent(_ action: Action, _ events: [Event]?) {
        guard let event = events?.first(where: { $0.type == action }) else {
            return
        }

        Task {
            do {
                try await repository.trackEngagementEvent(urls: event.urls)
            } catch {}
        }
    }

    internal func callbackTrackingEvent(_ event: TrackingEvent) {
        Task {
            await MainActor.run {
                gravityEventCallback?(event)
            }
        }
    }

    @MainActor private func isViewControllerActive(_ viewController: UIViewController) -> Bool {
        viewController.view.window != nil
            && !viewController.isBeingDismissed
            && !viewController.isMovingFromParent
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
