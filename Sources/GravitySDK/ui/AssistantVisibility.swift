import SwiftUI
import UIKit

/// Global frame of the area where chat content can be seen; zero while that content is hidden.
private struct AssistantViewportKey: EnvironmentKey {
    static let defaultValue: CGRect = .zero
}

extension EnvironmentValues {
    var assistantViewport: CGRect {
        get { self[AssistantViewportKey.self] }
        set { self[AssistantViewportKey.self] = newValue }
    }
}

extension View {

    /// Calls `onShown` once per `key` when any part of the view is inside `assistantViewport`
    /// while the app is active.
    func onAssistantShown(key: AnyHashable, perform onShown: @escaping () -> Void) -> some View {
        modifier(AssistantShownModifier(key: key, onShown: onShown))
    }
}

private struct AssistantShownModifier: ViewModifier {
    let key: AnyHashable
    let onShown: () -> Void

    @Environment(\.assistantViewport) private var viewport

    @State private var frame: CGRect = .zero
    @State private var reportedKey: AnyHashable?

    func body(content: Content) -> some View {
        content
            .background(
                GeometryReader { geometry in
                    Color.clear
                        .preference(key: ShownFramePreferenceKey.self, value: geometry.frame(in: .global))
                        .onPreferenceChange(ShownFramePreferenceKey.self) { newFrame in
                            frame = newFrame
                            check(frame: newFrame, viewport: viewport)
                        }
                }
                .allowsHitTesting(false)
            )
            // Closures get the new values explicitly: they still see the previous render.
            .onChange(of: viewport) { check(frame: frame, viewport: $0) }
            .onChange(of: key) { _ in check(frame: frame, viewport: viewport) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                check(frame: frame, viewport: viewport)
            }
    }

    private func check(frame: CGRect, viewport: CGRect) {
        guard reportedKey != key, UIApplication.shared.applicationState == .active else { return }
        let visible = frame.intersection(viewport)
        guard !visible.isNull, visible.width > 0, visible.height > 0 else { return }
        reportedKey = key
        onShown()
    }
}

private struct ShownFramePreferenceKey: PreferenceKey {
    static var defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}
