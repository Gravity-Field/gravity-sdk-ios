import SwiftUI
import UIKit

/// Adds selector readiness to arbitrary SwiftUI content without replacing its
/// layout, gestures, accessibility, or visual appearance.
public struct GravityAnchorSwiftUIView<Content: View>: View {
    private let selector: String
    private let pageContext: PageContext?
    private let content: (@escaping () -> Void) -> Content
    @StateObject private var state = AnchorReadiness()

    public init(selector: String, pageContext: PageContext? = nil,
                @ViewBuilder content: @escaping (@escaping () -> Void) -> Content) {
        self.selector = selector
        self.pageContext = pageContext
        self.content = content
    }

    public var body: some View {
        content { state.onReady() }
            .background(AnchorProbe(selector: selector, pageContext: pageContext, state: state)
                .allowsHitTesting(false)
                .accessibilityHidden(true))
    }
}

private final class AnchorReadiness: ObservableObject {
    weak var view: GravityAnchorView?
    private var readyBeforeMount = false
    private var disposed = false
    func onReady() {
        guard !disposed else { return }
        if let view { view.onReady() }
        else { readyBeforeMount = true }
    }
    func mount(_ view: GravityAnchorView) {
        disposed = false
        self.view = view
        if readyBeforeMount { readyBeforeMount = false; view.onReady() }
    }
    func unmount(_ view: GravityAnchorView) {
        if self.view === view { self.view = nil }
        readyBeforeMount = false
        disposed = true
    }
}

private struct AnchorProbe: UIViewRepresentable {
    let selector: String
    let pageContext: PageContext?
    let state: AnchorReadiness
    func makeUIView(context: Context) -> GravityAnchorView {
        let view = GravityAnchorView(selector: selector)
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        view.backgroundColor = .clear
        view.initialize(pageContext: pageContext)
        state.mount(view)
        return view
    }
    func updateUIView(_ view: GravityAnchorView, context: Context) {
        view.semanticContentAttribute = context.environment.layoutDirection == .rightToLeft ? .forceRightToLeft : .forceLeftToRight
        view.selector = selector
        view.initialize(pageContext: pageContext)
        state.mount(view)
        view.anchorRegistration?.layoutChanged()
    }
    func makeCoordinator() -> AnchorReadiness { state }
    static func dismantleUIView(_ view: GravityAnchorView, coordinator: AnchorReadiness) {
        coordinator.unmount(view)
        view.disposeRegistration()
    }
}
