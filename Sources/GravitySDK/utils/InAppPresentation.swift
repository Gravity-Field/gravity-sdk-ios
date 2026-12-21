import Foundation

/// UI-thread state for one SDK-owned presentation. Completion follows physical dismissal.
internal final class InAppPresentation {
    private var step: UUID?
    private var stepRemoval = false
    private var stepClosed = false
    func beginStep() -> UUID? {
        guard isOpen, step == nil else { return nil }
        let token = UUID(); step = token
        return token
    }
    func ownsStep(_ token: UUID) -> Bool { step == token && (isOpen || stepClosed) }
    func beginStepRemoval(_ token: UUID) -> Bool {
        guard step == token, isOpen else { return false }
        stepRemoval = true
        return true
    }
    func endStep(_ token: UUID) {
        guard step == token else { return }
        step = nil; stepRemoval = false; stepClosed = false
    }
    private var isClosing = false
    private var result: Bool?
    private var removalWaiters: [(Bool) -> Void] = []
    var isOpen: Bool { result == nil && !isClosing }
    private let canDismiss: () -> Bool
    private let willClose: () -> Void
    private let performDismiss: (@escaping (Bool) -> Void) -> Void
    private let didDismiss: (Bool) -> Void

    init(canDismiss: @escaping () -> Bool = { true }, willClose: @escaping () -> Void = {},
         performDismiss: @escaping (@escaping (Bool) -> Void) -> Void,
         didDismiss: @escaping (Bool) -> Void) {
        self.canDismiss = canDismiss
        self.willClose = willClose
        self.performDismiss = performDismiss
        self.didDismiss = didDismiss
    }

    /// UIKit may remove the host without invoking an SDK close action.
    func removedExternally() {
        guard result == nil, !isClosing else { return }
        step = nil
        isClosing = true
        willClose()
        result = true
        didDismiss(true)
    }

    /// A form-bearing ordinary step keeps the existing early dismissal, then
    /// attaches its destination after UIKit has completed removing that source.
    func afterCurrentDismissal(_ completion: @escaping (Bool) -> Void) {
        if let result { completion(result) }
        else if isClosing { removalWaiters.append(completion) }
        else { completion(false) }
    }

    /// The end of the display time is not a refusal: a step already being prepared still opens.
    func expire() {
        if isOpen, step != nil { stepRemoval = true }
        close()
    }

    func close(completion: @escaping (Bool) -> Void = { _ in }) {
        guard result == nil, !isClosing, canDismiss() else { completion(false); return }
        if !stepRemoval { step = nil }
        isClosing = true
        willClose()
        performDismiss { [self] success in
            guard result == nil else { return }
            result = success
            stepClosed = stepRemoval && success
            didDismiss(success)
            let waiters = removalWaiters; removalWaiters.removeAll()
            completion(success)
            waiters.forEach { $0(success) }
        }
    }
}

/// Weak references ensure an externally removed UI is not retained by the SDK.
internal final class InAppPresentationRegistry {
    private final class Entry {
        weak var presentation: InAppPresentation?
        let blocksTooltips: Bool
        init(_ presentation: InAppPresentation, blocksTooltips: Bool) {
            self.presentation = presentation
            self.blocksTooltips = blocksTooltips
        }
    }
    private var entries: [String: Entry] = [:]

    func register(_ presentation: InAppPresentation, contentId: String, blocksTooltips: Bool = false) {
        entries = entries.filter { $0.value.presentation != nil }
        entries[contentId] = Entry(presentation, blocksTooltips: blocksTooltips)
    }

    /// Any SDK in-app, including a snackbar, is still open.
    var containsOpen: Bool { entries.values.contains { $0.presentation?.isOpen == true } }

    var blocksTooltips: Bool {
        entries.values.contains { $0.blocksTooltips && $0.presentation?.isOpen == true }
    }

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

internal protocol GravityInAppHost: UIViewController {}

/// Observes host removal while leaving SDK-owned dismissal completion in charge.
internal class InAppHostingController<Content: View>: UIHostingController<Content>, GravityInAppHost {
    var onExternalRemoval: (() -> Void)?
    var observesExternalRemoval: Bool { true }
    private var hasAppeared = false

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard hasAppeared, observesExternalRemoval else { return }
        if isBeingDismissed || presentingViewController == nil
            || (presentedViewController == nil && viewIfLoaded?.window == nil) {
            onExternalRemoval?()
        }
    }
}
#endif
