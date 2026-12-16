import Foundation

/// Geometry acceptance and once-only appearance events shared by live delivery
/// and the platform-independent fixture driver. Visibility requires frame evidence.
internal final class TooltipAppearance {
    /// Owner decision M7-1: visible impression uses the first attached frame.
    /// The tested half-visible policy stays internal; attach/impression and gate ownership are shared.
    enum VisibilityPolicy { case attachedFrame, anchorHalfVisible }
    private let visibilityPolicy: VisibilityPolicy
    private let session: ModalImpressionSession
    private let onImpression: () -> Void
    private var attached = false

    init(session: ModalImpressionSession, visibilityPolicy: VisibilityPolicy = .attachedFrame, onImpression: @escaping () -> Void) {
        self.visibilityPolicy = visibilityPolicy
        self.session = session; self.onImpression = onImpression
    }

    @discardableResult func attach(_ geometry: TooltipGeometry) -> Bool {
        guard !attached, geometry.rect != nil else { return false }
        attached = true
        onImpression()
        return true
    }

    func sample(visible: Bool, anchorVisibleFraction: CGFloat = 1) {
        guard attached, visible else { return }
        if visibilityPolicy == .anchorHalfVisible && anchorVisibleFraction < 0.5 { return }
        session.confirmFrame(isActive: true)
    }
}
