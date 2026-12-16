import UIKit

/// Window-level keyboard observation also reaches Escape while a host text
/// field, rather than the tooltip, owns first responder.
@MainActor internal final class TooltipKeyboardEscapeObserver: UIGestureRecognizer {
    private let close: () -> Bool
    init(close: @escaping () -> Bool) {
        self.close = close
        super.init(target: nil, action: nil)
        allowedTouchTypes = []
    }
    func keyDown(_ code: UIKeyboardHIDUsage) -> Bool {
        code == .keyboardEscape && close()
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) {
        let handled = presses.contains { press in press.key.map { keyDown($0.keyCode) } ?? false }
        state = handled ? .recognized : .failed
    }
}
