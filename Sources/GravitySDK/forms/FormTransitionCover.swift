import UIKit

/// Keeps the committed source frame visible while UIKit exchanges presentation
/// controllers. The prepared destination enters without animation and is revealed
/// after its first two layout/display cycles, including sheet state attachment.
internal final class FormTransitionCover: NSObject {
    private var snapshot: UIView?
    private weak var destination: UIView?
    private var link: CADisplayLink?
    private var frames = 0
    private var completion: (() -> Void)?

    init?(source: UIView, completion: @escaping () -> Void) {
        guard let window = source.window else { return nil }
        let frame = source.snapshotView(afterScreenUpdates: false) ?? UIView(frame: source.bounds)
        snapshot = frame
        self.completion = completion
        super.init()
        frame.frame = source.convert(source.bounds, to: window)
        frame.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        frame.accessibilityIdentifier = "gravity.form.transition"
        frame.accessibilityElementsHidden = true
        window.addSubview(frame)
    }
    func reveal(afterLayoutOf view: UIView) {
        guard completion != nil, link == nil else { return }
        destination = view
        view.layoutIfNeeded()
        if let snapshot { snapshot.superview?.bringSubviewToFront(snapshot) }
        let link = CADisplayLink(target: self, selector: #selector(frame))
        self.link = link
        link.add(to: .main, forMode: .common)
    }
    @objc private func frame() {
        guard destination?.window != nil else {
            finish()
            return
        }
        frames += 1
        if frames >= 2 { finish() }
    }
    func finish() {
        link?.invalidate()
        link = nil
        snapshot?.removeFromSuperview()
        snapshot = nil
        let done = completion
        completion = nil
        done?()
    }
    deinit {
        link?.invalidate()
        snapshot?.removeFromSuperview()
    }
}
