import SwiftUI
import UIKit

/// Physical source ownership is separate from the shared campaign form session.
internal final class FormOpening {
    let id: UUID
    let session: FormSession
    let content: CampaignContent
    let binding: CampaignContent
    let campaign: Campaign
    var impression: ModalImpressionSession?
    var transitionCover: FormTransitionCover?
    weak var controller: UIViewController?
    weak var host: UIViewController?
    weak var presentation: InAppPresentation?
    private let lock = NSLock()
    private var quiet = false
    var appeared = false
    var dismissForStep: ((@escaping (Bool) -> Void) -> Void)?
    var onExternalDismiss: (() -> Void)?
    private var removed = false
    func markDismissed() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !removed else { return false }
        removed = true
        return true
    }
    var isSilent: Bool {
        lock.lock()
        defer { lock.unlock() }
        return quiet
    }
    func silence() {
        lock.lock()
        quiet = true
        lock.unlock()
    }
    init(
        session: FormSession, content: CampaignContent, binding: CampaignContent, campaign: Campaign, owner: UUID? = nil
    ) {
        self.session = session
        self.content = content
        self.binding = binding
        self.campaign = campaign
        self.id = owner ?? session.currentOwner
    }
    var variation: CampaignVariation? {
        campaign.payload.first { $0.contents.contains { $0.contentId == binding.contentId } }
    }
}
private struct FormOpeningKey: EnvironmentKey { static let defaultValue: FormOpening? = nil }
extension EnvironmentValues {
    var gravityFormOpening: FormOpening? {
        get { self[FormOpeningKey.self] }
        set { self[FormOpeningKey.self] = newValue }
    }
}
internal struct ObserveForm<Content: View>: View {
    @ObservedObject var session: FormSession
    let content: () -> Content
    var body: some View { content() }
}

internal final class FormOpeningRegistry {
    private final class WeakOpening {
        weak var value: FormOpening?
        init(_ value: FormOpening) { self.value = value }
    }
    private let lock = NSLock()
    private var entries: [WeakOpening] = []
    func register(_ opening: FormOpening) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.value == nil }
        entries.append(WeakOpening(opening))
    }
    func invalidateForms() {
        lock.lock()
        let current = entries.compactMap(\.value)
        lock.unlock()
        for opening in current where opening.session.hasFormElements {
            opening.silence()
            _ = opening.session.finish(.invalidated)
            let remove = { [weak opening] in
                guard let opening else { return }
                opening.transitionCover?.finish()
                opening.controller?.view.endEditing(true)
                opening.controller?.view.isHidden = true
                if let cover = opening.controller?.presentedViewController {
                    // The host owns the cover. Observe its removal rather than
                    // asking UIKit to dismiss it on behalf of the SDK form.
                    guard !cover.children.contains(where: { $0 is FormCoverRemovalObserver }) else { return }
                    let observer = FormCoverRemovalObserver { [weak opening] in opening?.presentation?.close() }
                    cover.addChild(observer)
                    cover.view.addSubview(observer.view)
                    observer.didMove(toParent: cover)
                } else {
                    opening.presentation?.close()
                }
            }
            if Thread.isMainThread { remove() } else { DispatchQueue.main.async(execute: remove) }
        }
    }
}

/// A child receives disappearance even when the host cover uses overFullScreen,
/// which does not deliver another viewDidAppear to the hidden source form.
private final class FormCoverRemovalObserver: UIViewController {
    private let removed: () -> Void
    init(removed: @escaping () -> Void) {
        self.removed = removed
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    override func loadView() {
        view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard parent?.isBeingDismissed == true || parent?.presentingViewController == nil else { return }
        DispatchQueue.main.async { [self] in
            removed()
            willMove(toParent: nil)
            view.removeFromSuperview()
            removeFromParent()
        }
    }
}
