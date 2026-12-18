import SwiftUI

private struct ContentCurrentKey: EnvironmentKey {
    static let defaultValue: () -> Bool = { true }
}

extension EnvironmentValues {
    var gravityContentIsCurrent: () -> Bool {
        get { self[ContentCurrentKey.self] }
        set { self[ContentCurrentKey.self] = newValue }
    }
}

struct ContentVisibilityTracker<Content: View>: View {
    let content: CampaignContent
    let campaign: Campaign
    var openingId: UUID? = nil
    var firstVisible: (UUID?) -> Bool = { _ in true }
    @ViewBuilder let view: () -> Content

    var body: some View {
        VisibilityDetector(
            onVisible: {
                guard firstVisible(openingId) else { return }
                ContentEventService.instance.sendContentVisibleImpression(
                    content,
                    campaign,
                    openingId: openingId
                )
            },
            view: view
        )
    }
}
