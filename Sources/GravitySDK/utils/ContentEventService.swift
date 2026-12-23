import Foundation

internal class ContentEventService {

    static let instance = ContentEventService()

    private init() {}

    private let repository = GravityRepository.instance


    func sendContentLoaded(
        _ content: CampaignContent,
        _ campaign: Campaign,
        callbackTrackingEvent: Bool = true,
        delayTime: Int = 0,
        isValid: @escaping () -> Bool = { true }
    ) {
        guard isValid() else { return }
        if callbackTrackingEvent {
            GravitySDK.instance.callbackTrackingEvent(
                ContentLoadEvent(content: content, campaign: campaign, delayTime: delayTime), isValid: isValid
            )
        }
        
        guard let onLoad = content.variables?.onLoad else { return }
        trackEngagement(contentAction: onLoad, content: content, isValid: isValid)
    }

    func sendContentImpression(
        _ content: CampaignContent,
        _ campaign: Campaign,
        callbackTrackingEvent: Bool = true
    ) {
        if callbackTrackingEvent {
            GravitySDK.instance.callbackTrackingEvent(
                ContentImpressionEvent(content: content, campaign: campaign)
            )
        }
        
        guard let onImpression = content.variables?.onImpression else { return }
        trackEngagement(contentAction: onImpression, content: content)
    }

    func sendContentVisibleImpression(
        _ content: CampaignContent,
        _ campaign: Campaign,
        callbackTrackingEvent: Bool = true,
        openingId: UUID? = nil
    ) {
        let visibility = content.inlineVisibleImpression
        let sdk = GravitySDK.instance
        if callbackTrackingEvent, visibility?.claimCallback() ?? true {
            sdk.callbackTrackingEvent(ContentVisibleImpressionEvent(content: content, campaign: campaign))
        }
        if let visibility, !visibility.claim() { return }
        let scope = visibility?.id ?? openingId
        sdk.presentationGate.visible(contentId: content.contentId)
        // Visibility is a tracking event even when no custom onVisible action is configured.
        let action = content.variables?.onVisibleImpression?.action ?? .visibleImpression
        if case .unknown = action { return }
        guard let event = content.events?.first(where: { $0.type == action }), !event.urls.isEmpty else {
            visibility?.release()
            GravityLogger.e("ContentEvent", "Visible impression has no tracking URL")
            return
        }
        Task {
            let result = await sdk.visibleImpressionDelivery.deliverReportingFailure(urls: event.urls, scope: scope)
            if !result.delivered { visibility?.release() }
            if result.delivered {
                if action != .visibleImpression { return }
                sdk.presentationGate.acknowledged(contentId: content.contentId)
            } else if let failure = result.failure, !ReportPolicy.isCancellation(failure) {
                // Classified by its cause: network retries alone send no report.
                GravityLogger.e("ContentEvent", "Visible impression delivery failed after retries", failure)
            } else {
                GravityLogger.e("ContentEvent", "Visible impression delivery cancelled", sendToBack: false)
            }
        }
    }

    /// One attempt per opening. Host/custom visibility notifications survive missing URLs
    /// and persistence failure; a network WRIMP still requires successful persistence first.
    /// `notifies` is false for a variation that is empty on purpose: nothing has appeared.
    func sendModalVisibleImpression(
        _ content: CampaignContent, _ campaign: Campaign, sdk: GravitySDK,
        openingId: UUID, scope: String, trackingApiKey: String? = nil, notifies: Bool = true
    ) -> Bool {
        // Appearance keeps the bounded EGO-248 fence even without a durable WRIMP.
        sdk.presentationGate.visible(contentId: content.contentId)
        func notifyAppearance() {
            guard notifies else { return }
            sdk.callbackTrackingEvent(ContentVisibleImpressionEvent(content: content, campaign: campaign))
            if let custom = content.variables?.onVisibleImpression, custom.action != .visibleImpression {
                trackEngagement(contentAction: custom, content: content, apiKey: trackingApiKey)
            }
        }
        guard let event = content.events?.first(where: { $0.type == .visibleImpression }),
              !event.urls.isEmpty, let store = sdk.visibleImpressionDelivery.store else {
            GravityLogger.e("ContentEvent", "Modal visible impression has no tracking URL", sendToBack: false)
            notifyAppearance()
            return false
        }
        var seen: Set<String> = []
        let urls = event.urls.filter { seen.insert($0).inserted }
        store.enqueue(.init(id: openingId, scope: scope,
            campaignId: campaign.payload.first?.campaignId ?? content.contentId,
            contentId: content.contentId, urls: urls)) { result in
            switch result {
            case .success:
                // Complete the gate transition before the store wakes its current sender.
                sdk.presentationGate.scoped {
                    guard sdk.impressionScope == scope else { return }
                    sdk.presentationGate.visible(contentId: content.contentId, durable: true)
                }
            case .failure:
                GravityLogger.e("ContentEvent", "Unable to persist modal visible impression", sendToBack: false)
            }
            notifyAppearance()
        }
        return true
    }

    func sendContentClosed(
        _ content: CampaignContent,
        _ campaign: Campaign,
        callbackTrackingEvent: Bool = true,
        releaseGate: Bool = true
    ) {
        if releaseGate { GravitySDK.instance.presentationGate.closed(contentId: content.contentId) }
        if callbackTrackingEvent {
            GravitySDK.instance.callbackTrackingEvent(
                ContentCloseEvent(content: content, campaign: campaign)
            )
        }
        
        guard let onClose = content.variables?.onClose else { return }
        trackEngagement(contentAction: onClose, content: content)
    }

    /// Content clicks have no `Action` case: as an action, `click` would also enable buttons that use it.
    func sendContentClick(_ content: CampaignContent) {
        trackEvent(.unknown("click"), content: content)
    }

    private func trackEngagement(
        contentAction: ContentActionModel,
        content: CampaignContent,
        apiKey: String? = nil,
        isValid: @escaping () -> Bool = { true }
    ) {
        // A hook with an action the SDK does not know sends nothing, even if an event has that name.
        if case .unknown = contentAction.action { return }
        trackEvent(contentAction.action, content: content, apiKey: apiKey, isValid: isValid)
    }

    private func trackEvent(
        _ type: Action,
        content: CampaignContent,
        apiKey: String? = nil,
        isValid: @escaping () -> Bool = { true }
    ) {
        guard let event = content.events?.first(where: { $0.type == type }) else {
            return
        }
        Task {
            guard isValid() else { return }
            do {
                if let apiKey { try await repository.trackEngagementEvent(urls: event.urls, apiKey: apiKey) }
                else { try await repository.trackEngagementEvent(urls: event.urls) }
            } catch {
                guard !ReportPolicy.isCancellation(error) else { return }
                GravityLogger.e("ContentEvent", "Engagement delivery failed", error)
            }
        }
    }
}
