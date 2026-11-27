import Foundation

/// UI-thread state for one SDK-owned presentation. Completion follows physical dismissal.
internal final class InAppPresentation {
    private var isClosing = false
    private var result: Bool?
    var isOpen: Bool { result == nil && !isClosing }
    private let willClose: () -> Void
    private let performDismiss: (@escaping (Bool) -> Void) -> Void
    private let didDismiss: (Bool) -> Void

    init(willClose: @escaping () -> Void = {},
         performDismiss: @escaping (@escaping (Bool) -> Void) -> Void,
         didDismiss: @escaping (Bool) -> Void) {
        self.willClose = willClose
        self.performDismiss = performDismiss
        self.didDismiss = didDismiss
    }

    /// UIKit may remove the host without invoking an SDK close action.
    func removedExternally() {
        guard result == nil, !isClosing else { return }
        isClosing = true
        willClose()
        result = true
        didDismiss(true)
    }

    func close(completion: @escaping (Bool) -> Void = { _ in }) {
        guard result == nil, !isClosing else { completion(false); return }
        isClosing = true
        willClose()
        performDismiss { [self] success in
            guard result == nil else { return }
            result = success
            didDismiss(success)
            completion(success)
        }
    }
}

/// Weak references ensure an externally removed UI is not retained by the SDK.
internal final class InAppPresentationRegistry {
    private final class Entry {
        weak var presentation: InAppPresentation?
        init(_ presentation: InAppPresentation) { self.presentation = presentation }
    }
    private var entries: [String: Entry] = [:]

    func register(_ presentation: InAppPresentation, contentId: String) {
        entries = entries.filter { $0.value.presentation != nil }
        entries[contentId] = Entry(presentation)
    }

    /// Any SDK in-app, including a snackbar, is still open.
    var containsOpen: Bool { entries.values.contains { $0.presentation?.isOpen == true } }

    func remove(_ presentation: InAppPresentation?, contentId: String) {
        if entries[contentId]?.presentation === presentation { entries.removeValue(forKey: contentId) }
    }

    func dismiss(contentId: String, completion: @escaping (Bool) -> Void) {
        guard let presentation = entries[contentId]?.presentation else {
            entries.removeValue(forKey: contentId)
            completion(false)
            return
        }
        presentation.close(completion: completion)
    }
}

#if canImport(UIKit)
import UIKit
import SwiftUI
import ObjectiveC

/// Keeps an uncontained overlay alive without outliving its container.
internal final class SnackbarContainerHostOwner {
    private let host: UIViewController
    private weak var container: UIViewController?
    private let onRemoval: () -> Void

    init(host: UIViewController, onRemoval: @escaping () -> Void) {
        self.host = host
        self.onRemoval = onRemoval
    }

    private var associationKey: UnsafeRawPointer {
        UnsafeRawPointer(Unmanaged.passUnretained(host).toOpaque())
    }

    func attach(to container: UIViewController) {
        self.container = container
        objc_setAssociatedObject(container, associationKey, self, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    func releaseHost() {
        guard let container else { return }
        objc_setAssociatedObject(container, associationKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    deinit { onRemoval() }
}

/// Observes host removal while leaving SDK-owned dismissal completion in charge.
internal final class InAppHostingController<Content: View>: UIHostingController<Content> {
    var onExternalRemoval: (() -> Void)?
    private var hasAppeared = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard hasAppeared else { return }
        if isBeingDismissed || presentingViewController == nil
            || (presentedViewController == nil && viewIfLoaded?.window == nil) {
            onExternalRemoval?()
        }
    }
}
#endif
