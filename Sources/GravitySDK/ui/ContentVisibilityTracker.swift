import SwiftUI

/// Compared by the load it belongs to: a bare closure in the environment is never equal
/// to its previous value and rebuilds every product card on each update of the placement.
struct ContentCurrentCheck: Equatable {
    let loadID: UUID?
    let isCurrent: () -> Bool

    func callAsFunction() -> Bool { isCurrent() }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.loadID == rhs.loadID }
}

private struct ContentCurrentKey: EnvironmentKey {
    static let defaultValue = ContentCurrentCheck(loadID: nil, isCurrent: { true })
}

extension EnvironmentValues {
    var gravityContentIsCurrent: ContentCurrentCheck {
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
