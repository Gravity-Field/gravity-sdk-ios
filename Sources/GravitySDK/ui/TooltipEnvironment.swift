import UIKit

/// Optional platform boundaries for deterministic frame, clock and accessibility hosts.
/// A normal SDK leaves this nil and uses UIKit observations and run-loop timers.
@MainActor internal final class TooltipEnvironment {
  var observeFrame: (@escaping () -> Void) -> (() -> Void) = { _ in {} }
  var schedule: (TimeInterval, @escaping () -> Void) -> (() -> Void) = { _, _ in {} }
  var transitioning: () -> Bool = { false }
  var visible: () -> Bool = { true }
  var measure: (CGSize) -> CGSize = { CGSize(width: $0.width, height: 80) }
  var announce: (Bool, UIView, String) -> Void = { _, _, _ in }
  var closeAction: () -> String = { TooltipStrings.close }
  var created: (GravityTooltipPresentation) -> Void = { _ in }
}
