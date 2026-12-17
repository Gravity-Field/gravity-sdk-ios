import Foundation

/// Owned by a loaded card, so disposing/recreating its SwiftUI view does not
/// repeat analytics. A new list response creates new card sessions.
internal final class InlineListCardImpressions {
    private var impressed = false
    private var visible = false
    private let onImpression: () -> Void
    private let onVisible: () -> Void

    init(onImpression: @escaping () -> Void, onVisible: @escaping () -> Void) {
        self.onImpression = onImpression
        self.onVisible = onVisible
    }

    func firstFrame() {
        guard !impressed else { return }
        impressed = true
        onImpression()
    }

    func becameVisible() {
        guard !visible else { return }
        visible = true
        onVisible()
    }
}
