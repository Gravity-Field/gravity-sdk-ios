import UIKit
import SwiftUI

/// One attached tooltip. All UI, timer and gesture callbacks share its close owner.
@MainActor internal final class GravityTooltipPresentation: NSObject {
    private weak var sdk: GravitySDK?
    private weak var host: UIViewController?
    private weak var window: UIWindow?
    private let anchor: GravityAnchorRegistration
    private let anchorOwnership = UUID()
    let content: CampaignContent
    private let campaign: Campaign
    private let settings: TooltipSettings
    private let pageContext: PageContext
    private let impression: ModalImpressionSession
    private let appearance: TooltipAppearance
    private var attachment: TooltipPresentationAttachment?
    private let valid: () -> Bool
    private let now: () -> TimeInterval
    private let announce: (Bool, UIView, String) -> Void
    private let visibleFrame: (UIView, UIWindow) -> Bool
    private let didRemove: (GravityTooltipPresentation) -> Void
    private let root = TooltipOverlayView()
    private let scroll = UIScrollView()
    private let visibilityView = UIView()
    private let arrow = CAShapeLayer()
    private let arrowStroke = CAShapeLayer()
    private let bodyOutline = CAShapeLayer()
    private let shadow = CAShapeLayer()
    private var hosting: UIHostingController<AnyView>?
    private var displayLink: CADisplayLink?
    private var pointer: TooltipPointerObserver?
    private var keyboardEscape: TooltipKeyboardEscapeObserver?
    private var timer: Timer?
    private var deadline: TimeInterval?
    private var remainingDuration: TimeInterval?
    private var hiddenSince: TimeInterval?
    private var hiddenTimer: Timer?
    private var stopFrames: (() -> Void)?
    private var stopTimer: (() -> Void)?
    private var stopHiddenTimer: (() -> Void)?
    private var environment: TooltipEnvironment? { sdk?.tooltipEnvironment }
    private var idleFrames = 0
    private var lastAnchorRect: CGRect?
    private var changeObserver: UUID?
    private var silent = false
    private var attached = false
    private var geometry: TooltipGeometry?
    private var heightLimitAtChoice: CGFloat?
    private var layoutInputs: LayoutInputs?
    private var layoutInvalidated = true
    private var observedBodySize: CGSize?
    private var naturalBodySize = CGSize.zero
    private weak var keyboardHostView: UIView?
    private var keyboardLayoutGuide: UILayoutGuide?
    private(set) var bodyMeasurementCount = 0

    private struct LayoutInputs: Equatable {
        let anchor: CGRect
        let safe: CGRect
        let systemSafe: CGRect
        let windowBounds: CGRect
        let keyboard: CGRect
        let nativeKeyboard: CGRect?
        let category: String
        let direction: Int
        let appearance: Int
        let scale: CGFloat
    }
    private(set) var presentation: InAppPresentation!
    var selector: String { anchor.selector }
    var anchorID: UUID { anchor.id }
    var isHidden: Bool { hiddenSince != nil }
    var isUsable: Bool {
        valid() && host?.viewIfLoaded?.window != nil && anchor.isEligibleForDelivery && !anchor.isDisposed
    }
    func deferUntilUnlock() { anchor.deferUntilUnlock(pageContext: pageContext) }

    func waitUntilStable() async -> Bool {
        let frames = TooltipStableFrames(abortIfUnavailable: true, environment: environment) { [weak self] in
            guard let self, self.valid(), self.anchor.isEligibleForDelivery else { return (nil, false) }
            return (self.anchor.windowRect, self.environment?.transitioning() ?? (self.host?.transitionCoordinator?.isAnimated == true))
        }
        let observation = anchor.observeChanges { [weak self, weak frames] in
            if self?.anchor.isEligibleForDelivery != true { frames?.cancel() }
        }
        defer { anchor.removeObserver(observation) }
        return await frames.wait()
    }

    init(sdk: GravitySDK, host: UIViewController, anchor: GravityAnchorRegistration,
         content: CampaignContent, campaign: Campaign, pageContext: PageContext,
         valid: @escaping () -> Bool, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         impressionSession: ModalImpressionSession? = nil,
         visibleFrame: @escaping (UIView, UIWindow) -> Bool = { view, window in
             MainActor.assumeIsolated { GravityTooltipPresentation.hasVisibleFrame(view, in: window) }
         },
         announce: @escaping (Bool, UIView, String) -> Void = { modal, view, text in
             MainActor.assumeIsolated {
                 UIAccessibility.post(notification: modal ? .screenChanged : .announcement, argument: modal ? view : text)
             }
         }, didRemove: @escaping (GravityTooltipPresentation) -> Void) {
        self.sdk = sdk; self.host = host; self.anchor = anchor; self.window = anchor.view?.window
        self.content = content; self.campaign = campaign; self.pageContext = pageContext
        self.settings = TooltipSettings(variables: content.variables ?? Variables())
        self.impression = impressionSession ?? sdk.makeModalImpressionSession(content, campaign)
        self.appearance = TooltipAppearance(session: self.impression, onImpression: { [weak sdk] in
            MainActor.assumeIsolated { sdk?.tooltipImpression(content, campaign) }
        })
        self.valid = valid; self.now = now; self.announce = announce; self.visibleFrame = visibleFrame; self.didRemove = didRemove
        super.init()
        self.hosting = UIHostingController(rootView: body(fillsViewport: false))
        scroll.scrollsToTop = false
        presentation = sdk.registerTooltip(content, campaign, impression: impression, shouldTrack: { [weak self] in
            guard let self else { return false }; return self.attached && !self.silent && self.valid()
        }, performDismiss: { [weak self] completion in
            guard let self else { completion(false); return }
            self.remove(); completion(true)
        })
        environment?.created(self)
    }

    /// Measurement has no side effects. It is also used during initial retry under reservation.
    func measure() -> Bool {
        guard valid(), let window, let hosting else { return false }
        let insets = window.safeAreaInsets
        var safe = anchor.visibleArea ?? window.bounds.inset(by: insets)
        let keyboard = sdk?.tooltipKeyboardState.frame ?? .null
        var nativeKeyboard: CGRect?
        let needsObservedFrame = keyboard.isNull && window.hasKeyboardResponder
        if #available(iOS 15.0, *), let view = host?.viewIfLoaded {
            // Layout guides also know an already visible keyboard when the SDK
            // starts after its notification. A resting guide lies below safe bounds.
            if keyboardHostView !== view {
                keyboardHostView = view
                keyboardLayoutGuide = view.keyboardLayoutGuide
            }
            if !attached { view.layoutIfNeeded() }
            if let guide = keyboardLayoutGuide { nativeKeyboard = view.convert(guide.layoutFrame, to: window) }
        }
        // A focused responder precedes the first keyboard frame notification.
        // Hold an existing tooltip through that gap; only initial attachment waits.
        guard let keyboardSafe = TooltipKeyboardState.safeRectangle(safe,
            observed: keyboard.isNull ? nil : window.convert(keyboard, from: window.screen.coordinateSpace),
            native: nativeKeyboard, requiresKnownFrame: needsObservedFrame && !attached) else { return false }
        safe = keyboardSafe
        let systemSafe = TooltipKeyboardState.safeRectangle(window.bounds.inset(by: insets),
            observed: keyboard.isNull ? nil : window.convert(keyboard, from: window.screen.coordinateSpace),
            native: nativeKeyboard, requiresKnownFrame: false) ?? .null
        guard anchor.visibleFraction(clippingTo: safe) >= 0.5,
              let rect = anchor.visibleWindowRect(clippingTo: safe) else { return false }
        let traits = window.traitCollection
        let direction: UIUserInterfaceLayoutDirection = anchor.view?.effectiveUserInterfaceLayoutDirection
            ?? (traits.layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight)
        let inputs = LayoutInputs(anchor: rect, safe: safe, systemSafe: systemSafe, windowBounds: window.bounds,
            keyboard: keyboard, nativeKeyboard: nativeKeyboard,
            category: traits.preferredContentSizeCategory.rawValue, direction: direction.rawValue,
            appearance: traits.userInterfaceStyle.rawValue, scale: traits.displayScale)
        if attached, hiddenSince == nil, !layoutInvalidated, inputs == layoutInputs { return geometry?.rect != nil }
        // Hosting bars can collapse while scrolling. Only system geometry re-arms D1.
        let keepsSide = attached && hiddenSince == nil
            && layoutInputs?.systemSafe == systemSafe && layoutInputs?.windowBounds == window.bounds
        var choseSide = !keepsSide
        var measured = TooltipDecisionGeometry.measure(anchor: rect, safe: safe, settings: settings,
            rtl: direction == .rightToLeft, side: keepsSide ? geometry?.direction : nil,
            heightLimitAtChoice: keepsSide ? heightLimitAtChoice : nil) { limit in
            self.measureBody(limit: limit)
        }
        if keepsSide, measured.0.rect == nil {
            // Exhausted horizontal room must not fabricate a D5 hide/re-show for a visible anchor.
            measured = TooltipDecisionGeometry.measure(anchor: rect, safe: safe, settings: settings,
                rtl: direction == .rightToLeft) { self.measureBody(limit: $0) }
            choseSide = true
        }
        geometry = measured.0
        guard let outer = measured.0.rect else { return false }
        if choseSide {
            heightLimitAtChoice = TooltipDecisionGeometry.heightLimit(anchor: rect, safe: safe,
                settings: settings, side: measured.0.direction)
        }
        root.frame = window.bounds
        let ext = settings.arrowHeight
        var body = outer
        switch measured.0.direction {
        case .bottom: body.origin.y += ext; body.size.height -= ext
        case .top: body.size.height -= ext
        case .right: body.origin.x += ext; body.size.width -= ext
        case .left: body.size.width -= ext
        }
        scroll.frame = body
        scroll.layer.cornerRadius = settings.radius
        scroll.clipsToBounds = true
        scroll.layer.borderColor = content.variables?.frameUI?.container.style?.outlineColor.map { UIColor($0).cgColor }
        scroll.layer.borderWidth = 0
        shadow.path = UIBezierPath(roundedRect: body, cornerRadius: settings.radius).cgPath
        shadow.fillColor = UIColor(content.variables?.frameUI?.container.style?.backgroundColor ?? Color(hex: "#333333")!).cgColor
        shadow.shadowColor = UIColor.black.cgColor
        shadow.shadowOpacity = 0.15; shadow.shadowRadius = 8; shadow.shadowOffset = CGSize(width: 0, height: 2)
        shadow.shadowPath = shadow.path
        // Keep the natural content height inside the styled, bounded viewport.
        hosting.rootView = self.body(fillsViewport: true)
        hosting.view.frame = CGRect(origin: .zero, size: CGSize(width: body.width, height: max(body.height, naturalBodySize.height)))
        scroll.contentSize = hosting.view.frame.size
        root.bodyRect = outer
        visibilityView.frame = outer
        drawArrow(measured.0, outer: outer)
        layoutInputs = inputs
        layoutInvalidated = false
        return true
    }

    private func body(fillsViewport: Bool) -> AnyView {
        AnyView(TooltipBody(content: content, campaign: campaign, radius: settings.radius, fillsViewport: fillsViewport,
            action: { [weak self] action in self?.action(action) }, contentSizeChanged: { [weak self] size in
                guard let self, self.observedBodySize != size else { return }
                self.observedBodySize = size
                self.layoutChanged()
            }).accessibilityElement(children: .contain)
            .accessibilityAction(named: Text(TooltipStrings.close)) { [weak self] in self?.close() }
            .accessibilityAction(.escape) { [weak self] in _ = self?.escape() })
    }

    private func measureBody(limit: CGSize) -> CGSize {
        if let environment { naturalBodySize = environment.measure(limit); return naturalBodySize }
        guard let hosting else { return .zero }
        let width = limit.width
        hosting.rootView = body(fillsViewport: false)
        hosting.view.bounds.size = CGSize(width: width, height: limit.height)
        bodyMeasurementCount += 1
        if #available(iOS 16.0, *) { naturalBodySize = hosting.sizeThatFits(in: CGSize(width: width, height: limit.height)) }
        else { naturalBodySize = hosting.view.systemLayoutSizeFitting(CGSize(width: width, height: 0),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel) }
        return CGSize(width: width, height: naturalBodySize.height)
    }

    func canAttach(measured: Bool = false) -> Bool {
        guard !attached, presentation.isOpen, valid(), GravityAnchorRegistry.shared.isCurrent(anchor), window != nil, host != nil, hosting != nil else { return false }
        return measured ? geometry?.rect != nil : measure()
    }
    func attach(measured: Bool = false) -> Bool {
        guard canAttach(measured: measured), let window, let hosting else { return false }
        attached = true
        anchor.tooltipOwner = anchorOwnership
        anchor.receivedTooltip()
        root.accessibilityIdentifier = "gravity.tooltip"
        root.backgroundColor = settings.config.showBackdrop ? UIColor(Color(hex: settings.config.backdropColor) ?? .black.opacity(0.3)) : .clear
        root.blocksOutside = settings.config.showBackdrop
        root.accessibilityViewIsModal = settings.config.showBackdrop
        root.escape = { [weak self] in self?.escape() ?? false }
        root.accessibilityCustomActions = [UIAccessibilityCustomAction(name: environment?.closeAction() ?? TooltipStrings.close) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.presentation.isOpen else { return false }
                self.close(); return true
            }
        }]
        scroll.accessibilityCustomActions = root.accessibilityCustomActions
        root.layer.insertSublayer(shadow, at: 0)
        root.addSubview(scroll); scroll.addSubview(hosting.view)
        hosting.view.backgroundColor = .clear
        root.layer.addSublayer(bodyOutline)
        root.layer.addSublayer(arrow)
        root.layer.addSublayer(arrowStroke)
        visibilityView.isUserInteractionEnabled = false
        visibilityView.isAccessibilityElement = false
        visibilityView.backgroundColor = .clear
        root.addSubview(visibilityView)
        window.addSubview(root)
        if !window.hasKeyboardResponder { root.becomeFirstResponder() }
        let bodyTap = UITapGestureRecognizer(target: self, action: #selector(bodyTapped(_:)))
        bodyTap.cancelsTouchesInView = false
        root.addGestureRecognizer(bodyTap)
        let pointer = TooltipPointerObserver { [weak self] point in
            self?.outsideTap(at: point)
        }
        window.addGestureRecognizer(pointer); self.pointer = pointer
        let keyboardEscape = TooltipKeyboardEscapeObserver { [weak self] in self?.escape() ?? false }
        window.addGestureRecognizer(keyboardEscape); self.keyboardEscape = keyboardEscape
        changeObserver = anchor.observeChanges { [weak self] in self?.layoutChanged() }
        restartTracking()
        remainingDuration = settings.config.autoDismissSeconds > 0 ? settings.config.autoDismissSeconds : nil
        resumeTimer()
        attachment = impression.tooltipScope.map(TooltipPresentationAttachment.init)
        sdk?.tooltipAttached(presentation, content: content, scope: impression.tooltipScope)
        if let geometry { appearance.attach(geometry) }
        // Impression callbacks are synchronous and may dismiss, remove the host
        // or change identity. The attachment happened, so report success to avoid
        // retrying this invocation, but never announce invalidated content.
        guard presentation.isOpen, valid() else {
            if presentation.isOpen { invalidate() }
            return true
        }
        (environment?.announce ?? announce)(settings.config.showBackdrop, hosting.view, content.variables?.elements?.compactMap(\.text).joined(separator: " ") ?? "")
        return true
    }

    func frame(sampleFrame: Bool = true) {
        guard attached, presentation.isOpen else { return }
        if !valid() { invalidate(); return }
        guard !anchor.isDisposed, anchor.view?.superview != nil else { endSilently(); return }
        if let hiddenSince, now() - hiddenSince >= 10 { endSilently(); return }
        if anchor.windowRect == nil || !anchor.isCurrent {
            hide()
            if sampleFrame { sampleIdleFrame() }
            return
        }
        guard measure() else { hide(); if sampleFrame { sampleIdleFrame() }; return }
        if hiddenSince != nil { reveal() }
        if deadline.map({ now() >= $0 }) == true { expire(); return }
        if sampleFrame, !impression.hasFired, let window, environment?.visible() ?? visibleFrame(visibilityView, window) {
            appearance.sample(visible: true, anchorVisibleFraction: anchor.visibleFraction(clippingTo: layoutInputs?.safe))
        }
        if sampleFrame { sampleIdleFrame() }
    }

    private func sampleIdleFrame() {
        let rect = anchor.windowRect
        if rect == lastAnchorRect { idleFrames += 1 } else { idleFrames = 0 }
        lastAnchorRect = rect
        if idleFrames >= 10 { displayLink?.invalidate(); displayLink = nil; stopFrames?(); stopFrames = nil }
    }
    private func restartTracking() {
        idleFrames = 0
        guard displayLink == nil, stopFrames == nil, presentation.isOpen else { return }
        if let environment { stopFrames = environment.observeFrame { [weak self] in self?.frame() }; return }
        let link = CADisplayLink(target: TooltipFrameProxy(self), selector: #selector(TooltipFrameProxy.frame))
        link.add(to: .main, forMode: .common); displayLink = link
    }
    private func layoutChanged() {
        guard attached, presentation.isOpen else { return }
        layoutInvalidated = true
        restartTracking()
        frame(sampleFrame: environment == nil)
    }
    private func hide() {
        guard hiddenSince == nil else { return }
        hiddenSince = now(); root.isHidden = true
        if root.isFirstResponder { root.resignFirstResponder() }
        if let deadline { remainingDuration = max(0, deadline - now()) }
        deadline = nil; timer?.invalidate(); timer = nil
        stopTimer?(); stopTimer = nil
        if let environment { stopHiddenTimer = environment.schedule(10) { [weak self] in self?.endSilently() }; return }
        let timeout = Timer(timeInterval: 10, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.endSilently() }
        }
        hiddenTimer = timeout; RunLoop.main.add(timeout, forMode: .common)
    }
    private func reveal() {
        hiddenSince = nil; hiddenTimer?.invalidate(); hiddenTimer = nil
        stopHiddenTimer?(); stopHiddenTimer = nil
        root.isHidden = false; layoutInvalidated = true
        if window?.hasKeyboardResponder == false { root.becomeFirstResponder() }
        resumeTimer()
    }
    private func resumeTimer() {
        guard let remainingDuration else { return }
        deadline = now() + remainingDuration
        if let environment { stopTimer = environment.schedule(remainingDuration) { [weak self] in self?.expire() }; return }
        let timer = Timer(timeInterval: max(0.001, remainingDuration), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.expire() }
        }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    private func endSilently() {
        guard presentation.isOpen else { return }
        silent = true
        anchor.ended(silently: true)
        presentation.expire()
    }
    @objc private func bodyTapped(_ recognizer: UITapGestureRecognizer) {
        guard root.bodyRect.contains(recognizer.location(in: root)) else { return }
        bodyTap()
    }
    func bodyTap() {
        func interactive(_ elements: [Element]) -> Bool {
            elements.contains { $0.onClick != nil || interactive($0.itemCard?.template.elements ?? []) }
        }
        if !interactive(content.variables?.elements ?? []) { close() }
    }

    static func hasVisibleFrame(_ view: UIView, in window: UIWindow) -> Bool {
        let activity = ModalFrameProbe.currentActivity(window)
        guard let rendered = view.layer.presentation(),
              ModalFrameProbe.FrameView.contentIsVisible(rendered: rendered, window: window,
                  applicationIsActive: activity.app, sceneIsActive: activity.scene) else { return false }
        let frame = rendered.convert(rendered.bounds, to: window.layer.presentation() ?? window.layer)
        guard frame.width > 0, frame.height > 0 else { return false }
        let clipped = frame.intersection(window.bounds)
        return !clipped.isNull && clipped.width * clipped.height / (frame.width * frame.height) >= 0.5
    }
    func outsideTap(at point: CGPoint) {
        guard attached, presentation.isOpen, !isHidden, !root.bodyRect.contains(point) else { return }
        if settings.config.dismissOnTapOutside { close() }
    }
    func escape() -> Bool {
        guard attached, presentation.isOpen, !isHidden else { return false }
        close(); return true
    }
    var isTracking: Bool { displayLink != nil || stopFrames != nil }
    var hiddenBudgetRemaining: TimeInterval? { hiddenSince.map { max(0, 10 - (now() - $0)) } }
    var endedSilently: Bool { silent }
    var observedGeometry: TooltipGeometry? { geometry }
    var overlayView: UIView { root }
    func takeAnchorOwnership(from previous: GravityTooltipPresentation?) {
        guard let previous, previous.anchorID == anchorID,
              anchor.tooltipOwner == previous.anchorOwnership else { return }
        anchor.tooltipOwner = anchorOwnership
    }
    var outerRect: CGRect? { geometry?.rect }
    /// The display time ended: a step already being prepared still opens.
    private func expire() {
        if presentation.isOpen && !silent && anchor.tooltipOwner == anchorOwnership { anchor.ended(silently: false) }
        presentation.expire()
    }
    func close(completion: @escaping (Bool) -> Void = { _ in }) {
        if presentation.isOpen && !silent && anchor.tooltipOwner == anchorOwnership { anchor.ended(silently: false) }
        presentation.close(completion: completion)
    }
    func invalidate() { silent = true; close() }
    func invalidateForIdentityChange() {
        if attached, presentation.isOpen, anchor.tooltipOwner == anchorOwnership {
            anchor.presentationInvalidatedForIdentity()
        }
        invalidate()
    }

    private func remove() {
        let ownsAnchor = anchor.tooltipOwner == anchorOwnership
        if ownsAnchor { anchor.tooltipOwner = nil }
        if !silent && ownsAnchor { anchor.ended(silently: false) }
        timer?.invalidate(); timer = nil
        stopTimer?(); stopTimer = nil; stopHiddenTimer?(); stopHiddenTimer = nil; stopFrames?(); stopFrames = nil
        hiddenTimer?.invalidate(); hiddenTimer = nil
        if let changeObserver { anchor.removeObserver(changeObserver) }; changeObserver = nil
        displayLink?.invalidate(); displayLink = nil
        if let pointer { window?.removeGestureRecognizer(pointer) }; pointer = nil
        if let keyboardEscape { window?.removeGestureRecognizer(keyboardEscape) }; keyboardEscape = nil
        hosting?.willMove(toParent: nil); hosting?.view.removeFromSuperview(); hosting?.removeFromParent()
        root.removeFromSuperview()
        impression.disappeared()
        attachment?.finish(); attachment = nil
        // Registry removal and close tracking finish before the next queued tooltip.
        DispatchQueue.main.async { [self] in didRemove(self) }
    }
    func action(_ action: OnClickModel) {
        guard presentation.isOpen, valid(), let sdk, let host else { return }
        sdk.onClickHandler(onClickModel: action, content: content, campaign: campaign, viewController: host,
                           impressionSession: impression, sourcePresentation: presentation, closeTrackedOnDismiss: true,
                           dismissForStep: { [weak self] completion in
                               guard let self else { completion(false); return }
                               self.silent = true
                               self.presentation.close(completion: completion)
                           }, pageContext: pageContext, trackingApiKey: sdk.apiKey,
                           dismissCallback: { [weak self] in self?.close() })
    }
    private func drawArrow(_ g: TooltipGeometry, outer: CGRect) {
        guard let tip = g.tip else { return }
        let p = CGPoint(x: outer.minX + tip.x, y: outer.minY + tip.y)
        let half = g.arrowWidth / 2, height = g.arrowHeight
        let first: CGPoint, second: CGPoint, overlap: CGPoint
        switch g.arrowDirection {
        case .top:
            first = CGPoint(x: p.x-half, y: p.y+height); second = CGPoint(x: p.x+half, y: p.y+height)
            overlap = CGPoint(x: 0, y: 1)
        case .bottom:
            first = CGPoint(x: p.x-half, y: p.y-height); second = CGPoint(x: p.x+half, y: p.y-height)
            overlap = CGPoint(x: 0, y: -1)
        case .left:
            first = CGPoint(x: p.x+height, y: p.y-half); second = CGPoint(x: p.x+height, y: p.y+half)
            overlap = CGPoint(x: 1, y: 0)
        case .right:
            first = CGPoint(x: p.x-height, y: p.y-half); second = CGPoint(x: p.x-height, y: p.y+half)
            overlap = CGPoint(x: -1, y: 0)
        }
        let stroke = UIBezierPath()
        stroke.move(to: second)
        stroke.addLine(to: p)
        stroke.addLine(to: first)
        // Walk the perimeter once. Returning through the first base corner
        // retraces the tip edge and leaves only the overlap strip filled.
        let path = UIBezierPath(); path.move(to: p)
        path.addLine(to: first)
        path.addLine(to: CGPoint(x: first.x + overlap.x, y: first.y + overlap.y))
        path.addLine(to: CGPoint(x: second.x + overlap.x, y: second.y + overlap.y))
        path.addLine(to: second)
        path.close(); arrow.path = path.cgPath
        arrowStroke.path = stroke.cgPath
        arrowStroke.fillColor = UIColor.clear.cgColor
        let style = content.variables?.frameUI?.container.style
        arrow.fillColor = UIColor(settings.arrow?.color.flatMap(Color.init(hex:)) ?? style?.backgroundColor ?? Color(hex: "#333333")!).cgColor
        arrow.strokeColor = nil
        arrowStroke.strokeColor = style?.outlineColor.map { UIColor($0).cgColor }
        arrowStroke.lineWidth = style?.outlineColor == nil ? 0 : 1
        bodyOutline.path = UIBezierPath(roundedRect: scroll.frame, cornerRadius: settings.radius).cgPath
        bodyOutline.fillColor = UIColor.clear.cgColor
        bodyOutline.strokeColor = arrowStroke.strokeColor
        bodyOutline.lineWidth = arrowStroke.lineWidth
        // Cut the body edge at the arrow base, including for translucent arrow fills.
        let gap: CGRect
        switch g.arrowDirection {
        case .top: gap = CGRect(x: p.x - half, y: p.y + height - 2, width: g.arrowWidth, height: 4)
        case .bottom: gap = CGRect(x: p.x - half, y: p.y - height - 2, width: g.arrowWidth, height: 4)
        case .left: gap = CGRect(x: p.x + height - 2, y: p.y - half, width: 4, height: g.arrowWidth)
        case .right: gap = CGRect(x: p.x - height - 2, y: p.y - half, width: 4, height: g.arrowWidth)
        }
        let maskPath = UIBezierPath(rect: root.bounds); maskPath.append(UIBezierPath(rect: gap))
        let mask = CAShapeLayer(); mask.path = maskPath.cgPath; mask.fillRule = .evenOdd
        bodyOutline.mask = mask
    }
}

private struct TooltipBody: View {
    let content: CampaignContent
    let campaign: Campaign
    let radius: CGFloat
    let fillsViewport: Bool
    let action: (OnClickModel) -> Void
    let contentSizeChanged: (CGSize) -> Void
    var body: some View {
        let style = content.variables?.frameUI?.container.style
        let pad = style?.padding ?? GravityPadding(left: 12, right: 12, top: 10, bottom: 10)
        VStack(alignment: style?.contentAlignment?.toHorizontalAlignment() ?? .leading, spacing: 0) {
            GravityElements(content: content, campaign: campaign, onClickCallback: action)
        }
        .padding(EdgeInsets(top: pad.top, leading: pad.left, bottom: pad.bottom, trailing: pad.right))
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { proxy in
            Color.clear.preference(key: TooltipBodySizeKey.self, value: proxy.size)
        })
        .onPreferenceChange(TooltipBodySizeKey.self) { size in
            MainActor.assumeIsolated { contentSizeChanged(size) }
        }
        .frame(maxWidth: .infinity,
               maxHeight: fillsViewport ? .infinity : nil, alignment: style?.contentAlignment == .center ? .top : style?.contentAlignment == .end ? .topTrailing : .topLeading)
        .background(GravityBackgroundView(backgroundColor: style?.backgroundColor ?? Color(hex: "#333333"), backgroundImage: style?.backgroundImage, backgroundFit: style?.backgroundFit))
        .clipShape(RoundedRectangle(cornerRadius: radius))
    }
}

private struct TooltipBodySizeKey: PreferenceKey {
    static var defaultValue = CGSize.zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

private final class TooltipOverlayView: UIView {
    var bodyRect = CGRect.zero
    var blocksOutside = false
    var escape: () -> Bool = { false }
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { blocksOutside || bodyRect.contains(point) }
    override func accessibilityPerformEscape() -> Bool { escape() }
    override var canBecomeFirstResponder: Bool { true }
    override var keyCommands: [UIKeyCommand]? {
        isHidden ? nil : [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escapeKey))]
    }
    @objc private func escapeKey() { _ = escape() }
}

/// A completed tap observes host input without cancelling or delaying it.
internal struct TooltipTapSequence {
    private var origin: CGPoint?
    private var beganAt: TimeInterval = 0
    mutating func begin(at point: CGPoint, time: TimeInterval) { origin = point; beganAt = time }
    mutating func move(to point: CGPoint) {
        if let origin, hypot(point.x - origin.x, point.y - origin.y) > 10 { cancel() }
    }
    mutating func cancel() { origin = nil }
    mutating func end(at point: CGPoint, time: TimeInterval) -> Bool {
        move(to: point)
        defer { cancel() }
        return origin != nil && time - beganAt <= 0.5
    }
}

private final class TooltipPointerObserver: UIGestureRecognizer {
    private let tapped: (CGPoint) -> Void
    private var sequence = TooltipTapSequence()
    private weak var hostScroll: UIScrollView?
    init(_ tapped: @escaping (CGPoint) -> Void) {
        self.tapped = tapped; super.init(target: nil, action: nil)
        cancelsTouchesInView = false; delaysTouchesBegan = false; delaysTouchesEnded = false
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard touches.count == 1, let touch = touches.first else { sequence.cancel(); state = .failed; return }
        sequence.begin(at: touch.location(in: view), time: touch.timestamp)
        var ancestor = touch.view
        while let item = ancestor {
            if let scroll = item as? UIScrollView { hostScroll = scroll; break }
            ancestor = item.superview
        }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if let touch = touches.first { sequence.move(to: touch.location(in: view)) }
        if hostScroll?.isDragging == true { sequence.cancel() }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let touch = touches.first else { state = .failed; return }
        if hostScroll?.isDragging == true { sequence.cancel() }
        let point = touch.location(in: view)
        let isTap = sequence.end(at: point, time: touch.timestamp)
        state = isTap ? .recognized : .failed
        if isTap { tapped(point) }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { sequence.cancel(); state = .cancelled }
    override func reset() { super.reset(); sequence.cancel(); hostScroll = nil }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}

@MainActor private final class TooltipFrameProxy: NSObject {
    weak var tooltip: GravityTooltipPresentation?
    init(_ tooltip: GravityTooltipPresentation) { self.tooltip = tooltip }
    @objc func frame() { tooltip?.frame() }
}

/// Captures keyboard state from the first anchor or SDK initialization, including
/// keyboards shown before SDK initialization. Tooltip tracking remains frame-scoped.
internal final class TooltipKeyboardState {
    static let shared = TooltipKeyboardState()
    private let lock = NSLock()
    private var current: CGRect = .null
    private var observers: [NSObjectProtocol] = []
    var frame: CGRect { lock.lock(); defer { lock.unlock() }; return current }

    static func safeRectangle(_ safe: CGRect, observed: CGRect?, native: CGRect?, requiresKnownFrame: Bool) -> CGRect? {
        let nativeOcclusion = native.map { safe.intersection($0) }
        let nativeIsKnown = nativeOcclusion.map { !$0.isNull && $0.width > 0 && $0.height > 0 && $0.maxY >= safe.maxY } ?? false
        guard !requiresKnownFrame || observed != nil || nativeIsKnown else { return nil }
        var result = safe
        for frame in [observed, native].compactMap({ $0 }) {
            let occlusion = safe.intersection(frame)
            if !occlusion.isNull, occlusion.width > 0, occlusion.height > 0, occlusion.maxY >= safe.maxY {
                result.size.height = min(result.height, max(0, occlusion.minY - safe.minY))
            }
        }
        return result
    }
    private init() {
        for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                guard let self, let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
                self.lock.lock(); self.current = frame; self.lock.unlock()
            })
        }
    }
}

private extension UIView {
    var hasKeyboardResponder: Bool {
        (isFirstResponder && self is UIKeyInput) || subviews.contains { $0.hasKeyboardResponder }
    }
}
