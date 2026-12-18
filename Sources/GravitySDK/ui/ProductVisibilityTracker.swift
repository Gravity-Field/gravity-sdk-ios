import SwiftUI

struct ProductVisibilityTracker<Content: View>: View {
    @Environment(\.gravityContentIsCurrent) private var isCurrent
    let slot: Slot
    let content: CampaignContent
    let campaign: Campaign
    @ViewBuilder let view: () -> Content

    var body: some View {
        VisibilityDetector(
            onVisible: {
                guard isCurrent() else { return }
                ProductEventService.instance.sendProductVisibleImpression(
                    slot,
                    content,
                    campaign
                )
            },
            view: view
        )
    }
}
