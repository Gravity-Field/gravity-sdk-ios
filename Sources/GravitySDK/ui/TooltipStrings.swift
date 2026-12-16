import Foundation

internal enum TooltipStrings {
    static let bundle: Bundle = .module
    static var close: String {
        NSLocalizedString("gravity.tooltip.close", bundle: bundle, comment: "Close an anchored tooltip")
    }
}
