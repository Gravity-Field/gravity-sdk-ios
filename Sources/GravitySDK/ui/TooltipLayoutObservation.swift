import UIKit

/// Event-driven restarts allow the display link to sleep after ten idle frames.
@MainActor internal final class TooltipLayoutObservation {
    private var observations: [NSKeyValueObservation] = []
    private var notifications: [NSObjectProtocol] = []
    init(view: UIView, changed: @escaping @MainActor () -> Void) {
        let notify: () -> Void = {
            if Thread.isMainThread { MainActor.assumeIsolated { changed() } }
            else { Task { @MainActor in changed() } }
        }
        var current: UIView? = view
        while let item = current {
            observations.append(item.observe(\.bounds) { _, _ in notify() })
            observations.append(item.observe(\.center) { _, _ in notify() })
            observations.append(item.observe(\.transform) { _, _ in notify() })
            observations.append(item.observe(\.isHidden) { _, _ in notify() })
            observations.append(item.observe(\.alpha) { _, _ in notify() })
            // UIKit inserts/removes transition siblings without changing the
            // covered host's bounds, notably for over-fullscreen presentations.
            observations.append(item.layer.observe(\.sublayers) { _, _ in notify() })
            if let scroll = item as? UIScrollView {
                observations.append(scroll.observe(\.contentOffset) { _, _ in notify() })
            }
            current = item.superview
        }
        for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification,
                     UIApplication.didBecomeActiveNotification, UIDevice.orientationDidChangeNotification] {
            notifications.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in notify() })
        }
    }
    deinit { notifications.forEach(NotificationCenter.default.removeObserver) }
}

@MainActor internal final class TooltipStableFrames: NSObject {
    private var link: CADisplayLink?
    private var timer: Timer?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var previous: CGRect?
    private var stable = 0
    private let sample: () -> (CGRect?, Bool)
    private let abortIfUnavailable: Bool
    private let environment: TooltipEnvironment?
    private var stopFrames: (() -> Void)?
    private var stopTimer: (() -> Void)?
    init(abortIfUnavailable: Bool = false, environment: TooltipEnvironment? = nil, sample: @escaping () -> (CGRect?, Bool)) {
        self.sample = sample; self.abortIfUnavailable = abortIfUnavailable; self.environment = environment
    }
    func wait() async -> Bool {
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                if Task.isCancelled { finish(false); return }
                if let environment {
                    stopFrames = environment.observeFrame { [weak self] in self?.frame() }
                    stopTimer = environment.schedule(3) { [weak self] in self?.finish(true) }
                    return
                }
                let link = CADisplayLink(target: self, selector: #selector(frame))
                self.link = link; link.add(to: .main, forMode: .common)
                let timer = Timer(timeInterval: 3, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.finish(true) }
                }
                self.timer = timer; RunLoop.main.add(timer, forMode: .common)
            }
        }, onCancel: { Task { @MainActor [weak self] in self?.finish(false) } })
    }
    @objc private func frame() {
        let (rect, transitioning) = sample()
        if abortIfUnavailable && rect == nil { finish(false); return }
        if rect != nil, rect == previous, !transitioning { stable += 1 } else { stable = 0 }
        previous = rect
        if stable >= 2 { finish(true) }
    }
    func cancel() { finish(false) }
    private func finish(_ accepted: Bool) {
        stopFrames?(); stopFrames = nil; stopTimer?(); stopTimer = nil
        link?.invalidate(); link = nil; timer?.invalidate(); timer = nil
        let pending = continuation; continuation = nil; pending?.resume(returning: accepted)
    }
}
