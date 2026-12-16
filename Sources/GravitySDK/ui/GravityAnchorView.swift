import UIKit

/// Wrap host-owned views and call `onReady()` when the target is ready for
/// selector content. Registration alone never starts a content request.
public class GravityAnchorView: UIView {
    public override var frame: CGRect {
        didSet { anchorRegistration?.layoutChanged() }
    }
    @IBInspectable public var selector: String = "" {
        didSet {
            guard selector != oldValue else { return }
            anchorRegistration?.dispose()
            anchorRegistration = nil
            if window != nil { registerIfNeeded() }
        }
    }

    internal var anchorPageContext: PageContext?
    internal private(set) var anchorRegistration: GravityAnchorRegistration?
    internal private(set) var hasMounted = false

    public override init(frame: CGRect) {
        super.init(frame: frame)
        _ = TooltipKeyboardState.shared
    }
    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        _ = TooltipKeyboardState.shared
    }
    public convenience init(selector: String) {
        self.init(frame: .zero)
        self.selector = selector
    }

    public func initialize(pageContext: PageContext? = nil) {
        anchorPageContext = pageContext
    }

    public func onReady() {
        if anchorRegistration == nil, !hasMounted { createRegistration() }
        anchorRegistration?.onReady()
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            hasMounted = true
            registerIfNeeded()
        } else if let registration = anchorRegistration {
            registration.layoutChanged()
            GravityAnchorRegistry.unregister(registration)
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        anchorRegistration?.layoutChanged()
    }

    public override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        anchorRegistration?.layoutChanged()
    }

    public override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        anchorRegistration?.layoutChanged()
    }

    public override func didMoveToSuperview() {
        super.didMoveToSuperview()
        anchorRegistration?.layoutChanged()
    }

    private func createRegistration() {
        anchorRegistration = GravityAnchorRegistration(selector: selector, view: self)
    }

    private func registerIfNeeded() {
        if anchorRegistration == nil { createRegistration() }
        anchorRegistration?.mounted()
    }

    /// SwiftUI's dismantle is permanent disposal, unlike a UIKit view's
    /// temporary detachment and reattachment to its surviving host.
    internal func disposeRegistration() {
        anchorRegistration?.dispose()
        anchorRegistration = nil
    }

    deinit {
        // Registry entries do not retain this view. Purge its weak registration
        // on the UI actor without retaining host UI during disposal.
        let registration = anchorRegistration
        Task { @MainActor in registration?.dispose() }
    }
}
