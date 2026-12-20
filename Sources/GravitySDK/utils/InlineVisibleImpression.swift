import Foundation

/// Shared by the host's content value and the placement that loaded it.
/// Each placement fetch gets a fresh session, including coalesced responses.
internal final class InlineVisibleImpression {
    let id = UUID()
    let isCurrent: () -> Bool
    init(isCurrent: @escaping () -> Bool = { true }) { self.isCurrent = isCurrent }
    private let lock = NSLock()
    private var reported = false
    private var notified = false

    /// The SDK callback belongs to appearance, independently of URL delivery.
    func claimCallback() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard isCurrent(), !notified else { return false }
        notified = true
        return true
    }

    /// A failed delivery can be retried by a later host or SDK report.
    func release() {
        lock.lock(); defer { lock.unlock() }
        reported = false
    }

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard isCurrent(), !reported else { return false }
        reported = true
        return true
    }
}

extension ContentResponse {
    /// Prepare before load callbacks so the host can report visibility first.
    /// Copy per caller: the choose batcher can return one response to two placements.
    func preparingInlineVisibility(placeholderId: String? = nil, isCurrent: @escaping () -> Bool = { true }) -> ContentResponse {
        ContentResponse(user: user, data: data.map { campaign in
            return Campaign(selector: campaign.selector, payload: campaign.payload.map { variation in
                CampaignVariation(campaignId: variation.campaignId, experienceId: variation.experienceId,
                    variationId: variation.variationId, decisionId: variation.decisionId,
                    contents: variation.contents.map { content in
                        var content = content
                        if content.step == nil, content.isValidForInline,
                           placeholderId == nil || content.contentId == campaign.firstInlineRootContent(placeholderId: placeholderId)?.contentId {
                            content.inlineVisibleImpression = InlineVisibleImpression(isCurrent: isCurrent)
                        }
                        return content
                    })
            })
        })
    }
}
