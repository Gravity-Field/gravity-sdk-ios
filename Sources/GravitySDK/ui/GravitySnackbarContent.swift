import SwiftUI

struct GravitySnackbarContent: View {
    let content: CampaignContent
    let campaign: Campaign
    let impressionSession: ModalImpressionSession
    let dismissalTimer: SnackbarTimer
    var visibilityClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var animateEntrance: Bool = true
    var onImpression: () -> Void = {}
    let onClickCallback: (OnClickModel) -> Void
    let onDismiss: () -> Void
    /// The display time ended; a swipe by the user calls `onDismiss`.
    var onExpire: (() -> Void)?
    var onContentSizeChange: () -> Void = {}

    @State private var hasSentImpression = false

    @State private var hasStartedTimer = false
    @State var showSnackbar = false

    private var frameUi: FrameUI? {
        content.variables?.frameUI
    }

    private var container: Container? {
        frameUi?.container
    }

    private var style: Style? {
        container?.style
    }

    private var padding: GravityPadding? {
        style?.padding
    }

    private var onClick: OnClickModel? {
        container?.onClick
    }

    private var elements: [Element] {
        content.variables?.elements ?? []
    }

    private var texts: [Element] {
        elements.filter { $0.type == .text }
    }

    private var images: [Element] {
        elements.filter { $0.type == .image }
    }

    var body: some View {
        return Group {
            if let frameUi = frameUi, showSnackbar {
                contentView(frameUi: frameUi)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .ignoresSafeArea(.container, edges: .horizontal)
        .onAppear {
            if (content.variables?.elements ?? []).contains(where: { $0.formInput != nil || $0.onClick?.action == .submitForm }) {
                GravityLogger.i(prefix: "Form", "Snackbar does not host form controls")
            }
            guard !hasStartedTimer else { return }
            hasStartedTimer = true
            if animateEntrance { withAnimation(.easeOut(duration: 0.3)) { showSnackbar = true } }
            else { showSnackbar = true }

            startDismissalTimer()
        }
    }

    @MainActor private func startDismissalTimer() {
        let visible = $showSnackbar
        let dismiss = onExpire ?? onDismiss
        dismissalTimer.start(after: content.snackbarDuration) {
            withAnimation(.easeIn(duration: 0.3)) {
                visible.wrappedValue = false
            }
            try await Task.sleep(nanoseconds: 300_000_000)
            try Task.checkCancellation()
            dismiss()
        }
    }

    @ViewBuilder
    private func contentView(frameUi: FrameUI) -> some View {
        let container = frameUi.container
        let style = container.style
        let view: any View =
            switch content.templateSystemName {
            case .snackbar1: elementsContentView1()
            case .snackbar2: elementsContentView2()
            default: EmptyView()
            }

        ModalContentVisibilityTracker(session: impressionSession, minimumVisibleFraction: 0.5, visibleDuration: 1, now: visibilityClock,
            onFirstVisibleFrame: {
                guard !hasSentImpression else { return }
                hasSentImpression = true
                onImpression()
                ContentEventService.instance.sendContentImpression(content, campaign)
            }) {
            AnyView(view)
                .applyIf(padding != nil) { view in
                    view.padding(
                        EdgeInsets(
                            top: padding!.top,
                            leading: padding!.left,
                            bottom: padding!.bottom,
                            trailing: padding!.right
                        )
                    )
                }
                .frame(maxWidth: .infinity)
                .background(style?.backgroundColor ?? Color.white)
                .cornerRadius(style?.cornerRadius ?? 0)
        }
        .background(GeometryReader { geometry in
            Color.clear
                .onAppear { onContentSizeChange() }
                .onChange(of: geometry.size) { _ in onContentSizeChange() }
        })
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .applyIf(onClick != nil) { view in
            view.onTapGesture {
                onClickCallback(onClick!)
            }
        }
        .gesture(DragGesture().onEnded { value in
            // SwiftUI predicts a quarter second ahead; use release velocity,
            // independent of how long the finger has been dragging.
            guard showSnackbar, snackbarSwipeDismisses(translation: value.translation,
                predictedEnd: value.predictedEndTranslation, duration: 0.25) else { return }
            animateWithCompletion({ showSnackbar = false }, onDismiss)
        })
        .accessibilityAction(.escape) {
            guard showSnackbar else { return }
            animateWithCompletion({ showSnackbar = false }, onDismiss)
        }
    }

    @ViewBuilder
    private func elementsContentView1() -> some View {
        HStack(alignment: .center) {
            if let firstImage = images.first {
                GravityImage(
                    element: firstImage,
                    onClickCallback: onClickCallback, fillsLoadingWidth: false
                )
                Spacer().frame(width: 12)
            }

            VStack(alignment: .leading) {
                if let firstText = texts.first {
                    GravityText(
                        element: firstText,
                        onClickCallback: onClickCallback
                    )
                }

                if texts.count > 1, let secondText = texts.dropFirst().first {
                    Spacer().frame(height: 4)
                    GravityText(
                        element: secondText,
                        onClickCallback: onClickCallback
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if images.count > 1, let secondImage = images.dropFirst().first {
                Spacer().frame(width: 8)
                GravityImage(
                    element: secondImage,
                    onClickCallback: onClickCallback, fillsLoadingWidth: false
                )
            }
        }
    }

    @ViewBuilder
    internal func elementsContentView2() -> some View {

        let texts = elements.filter { $0.type == .text }

        let image = elements.first { $0.type == .image }

        let button = elements.first { $0.type == .button }

        HStack(alignment: .top) {
            if let image = image {
                GravityImage(element: image, onClickCallback: onClickCallback, fillsLoadingWidth: false)
                Spacer().frame(width: 12)
            }

            VStack(alignment: .leading) {
                if let firstText = texts.first {
                    GravityText(
                        element: firstText,
                        onClickCallback: onClickCallback
                    )
                }

                if texts.count > 1, let secondText = texts.dropFirst().first {
                    Spacer().frame(height: 4)
                    GravityText(
                        element: secondText,
                        onClickCallback: onClickCallback
                    )
                }

                if let button = button {
                    Spacer().frame(height: 12)
                    GravityButton(
                        element: button,
                        onClickCallback: onClickCallback
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

internal func snackbarSwipeDismisses(translation: CGSize, predictedEnd: CGSize, duration: TimeInterval) -> Bool {
    (predictedEnd.height - translation.height) / max(duration, 0.016) < -100
}

func animateWithCompletion(
    _ body: () -> Void,
    _ completion: @escaping () -> Void
) {
    withAnimation(.easeIn(duration: 0.3)) {
        body()
    }

    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
        completion()
    }
}
