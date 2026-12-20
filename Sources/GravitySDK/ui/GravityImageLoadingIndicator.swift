import SwiftUI
import UIKit

internal struct GravityImageLoadingIndicator: UIViewRepresentable {
    func makeUIView(context: Context) -> IndicatorHolder { IndicatorHolder() }
    func updateUIView(_ uiView: IndicatorHolder, context: Context) {}

    final class IndicatorHolder: UIView {
        private let spinner = UIActivityIndicatorView(style: .large)

        override init(frame: CGRect) {
            super.init(frame: frame)
            accessibilityElementsHidden = true
            spinner.sizeToFit()
            addSubview(spinner)
            spinner.startAnimating()
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            let side = max(0, min(36, bounds.width, bounds.height))
            let scale = side / spinner.bounds.width
            spinner.transform = CGAffineTransform(scaleX: scale, y: scale)
            spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
        }
    }
}
