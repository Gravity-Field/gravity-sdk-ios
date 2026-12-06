import SwiftUI
import UIKit

internal protocol FormHostProviding { var formOpening: FormOpening? { get } }
internal final class FormHostingController<Content: View>: InAppHostingController<Content>, FormHostProviding {
    override var observesExternalRemoval: Bool { formOpening?.session.hasFormElements != true }
    let formOpening: FormOpening?
    init(rootView: Content, opening: FormOpening?) {
        formOpening = opening
        super.init(rootView: rootView)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        formOpening?.transitionCover?.reveal(afterLayoutOf: view)
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard let opening = formOpening, opening.session.hasFormElements else { return }
        if isBeingDismissed || presentingViewController == nil {
            opening.transitionCover?.finish()
            opening.onExternalDismiss?()
        }
    }
}
