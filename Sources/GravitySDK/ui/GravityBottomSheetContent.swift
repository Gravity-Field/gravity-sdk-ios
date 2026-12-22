import SwiftUI
import UIKit

struct GravityBottomSheetContent: View {
    var formOpening: FormOpening? = nil
    let content: CampaignContent
    let campaign: Campaign
    let impressionSession: ModalImpressionSession
    let onBindClose: (@escaping () -> Void) -> Void
    let onClickCallback: (OnClickModel) -> Void
    let onDismiss: () -> Void
    var item: Item? = nil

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
    
    private var horizontalAlignment: HorizontalAlignment {
        style?.contentAlignment?.toHorizontalAlignment()
                                ?? HorizontalAlignment.center
    }
    
    private var close: Close? {
        frameUi?.close
    }

    private var sheetBackgroundColor: Color {
        style?.backgroundColor ?? Color(.systemBackground)
    }

    private var imagePrerollDelay: TimeInterval {
        hasUncachedRemoteImage ? 0.25 : 0
    }

    private var hasUncachedRemoteImage: Bool {
        if let backgroundImage = style?.backgroundImage,
           let url = EngagementTransport.url(backgroundImage),
           !url.isFileURL,
           !UIImageLoader.isCached(url)
        {
            return true
        }
        guard let elements = content.variables?.elements else { return false }
        return elements.contains { element in
            guard element.type == .image else { return false }
            guard let url = imageURL(for: element), !url.isFileURL else { return false }
            return !UIImageLoader.isCached(url)
        }
    }

    private func imageURL(for element: Element) -> URL? {
        let src: String?
        if let item = item, let key = element.src {
            src = item.values[key]
        } else {
            src = element.src
        }
        guard let src = src else { return nil }
        return EngagementTransport.url(src)
    }

    @State private var showSheet = false
    @State private var hasSentImpression = false
    @State private var contentHeight: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let bottom = formOpening?.session.hasFormElements == true
                ? (formOpening?.controller?.view.window?.safeAreaInsets.bottom ?? geometry.safeAreaInsets.bottom)
                : geometry.safeAreaInsets.bottom
            sheet(maximumContentHeight: max(0, geometry.size.height - (formOpening?.session.hasFormElements == true ? bottom : 0)),
                  bottomInset: bottom, maximumWidth: geometry.size.width)
        }
    }

    private func sheet(maximumContentHeight: CGFloat, bottomInset: CGFloat, maximumWidth: CGFloat) -> some View {
        let handleHeight = frameUi?.dragHandle.map { min($0.height + $0.margin.top + $0.margin.bottom, maximumContentHeight / 4) } ?? 0
        let availableContentHeight = max(0, maximumContentHeight - CGFloat(handleHeight))
        let contentOverflows = contentHeight > availableContentHeight + 0.5
        return CustomSheet(
                isPresented: $showSheet,
                cornerRadius: style?.cornerRadius ?? 0,
                imagePrerollDelay: imagePrerollDelay,
                onWillDismiss: {
                    impressionSession.explicitClose()
                },
                onDismiss: onDismiss,
                containerHeight: maximumContentHeight + bottomInset,
                animateEntrance: formOpening?.transitionCover == nil
            ) {
                ModalContentVisibilityTracker(session: impressionSession) {
                    VStack(spacing: 0) {
                        if let handle = frameUi?.dragHandle {
                            GravityDragHandle(handle: handle, maximumSize: CGSize(width: maximumWidth, height: handleHeight))
                                .frame(maxWidth: .infinity)
                                .background(sheetBackgroundColor)
                        }
                        ZStack {
                            ScrollView {
                                VStack(alignment: horizontalAlignment) {
                                    GravityElements(
                                        content: content,
                                        campaign: campaign,
                                        onClickCallback: onClickCallback,
                                        item: item
                                    )
                                }
                                .frame(maxWidth: .infinity)
                                .applyIf(padding != nil) {
                                    $0.padding(.init(
                                        top: padding!.top,
                                        leading: padding!.left,
                                        bottom: padding!.bottom,
                                        trailing: padding!.right
                                    ))
                                }
                                .background(
                                    GeometryReader { geometry in
                                        Color.clear
                                            .onAppear { contentHeight = geometry.size.height }
                                            .onChange(of: geometry.size.height) { contentHeight = $0 }
                                    }
                                )
                                .background(GravityScrollConfiguration(isEnabled: contentOverflows))
                                .gravityScrollContent()
                            }
                            .accessibilityIdentifier("gravity.form.scroll")
                            .gravityScrollBehavior(isEnabled: contentOverflows)
                            .frame(height: min(contentHeight, availableContentHeight))

                            if let close = close {
                                CloseButton(close: close, onClickCallback: onClickCallback)
                            }
                        }
                        .background(
                            GravityBackgroundView(
                                backgroundColor: sheetBackgroundColor,
                                backgroundImage: style?.backgroundImage,
                                backgroundFit: style?.backgroundFit
                            )
                        )

                        sheetBackgroundColor
                            .frame(height: bottomInset)
                    }
                    .frame(maxWidth: .infinity)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .onAppear {
                onBindClose {
                    showSheet = false
                }
                formOpening?.appeared = true
                // Returning from under a screen of the app does not reopen a closed sheet.
                if !hasSentImpression {
                    hasSentImpression = true
                    ContentEventService.instance.sendContentImpression(content, campaign)
                    showSheet = true
                }
            }
        .environment(\.gravityFormOpening, formOpening)
    }

}

private let customSheetOpenAnimationDuration: TimeInterval = 0.6

struct CustomSheet<Content: View>: View {
    @Binding var isPresented: Bool
    let cornerRadius: CGFloat
    let imagePrerollDelay: TimeInterval
    let onWillDismiss: () -> Void
    let onDismiss: () -> Void
    let containerHeight: CGFloat
    var animateEntrance: Bool = true
    var allowsDrag: Bool = true
    @ViewBuilder let content: () -> Content

    @State private var isVisible = false
    @State private var slideOffset: CGFloat = 0
    @State private var dimOpacity: CGFloat = 0
    @State private var dragOffset: CGFloat = 0
    @State private var revealWindow: GravityImageRevealWindow?

    private var screenHeight: CGFloat {
        max(1, containerHeight)
    }

    private var currentDimOpacity: CGFloat {
        max(0, dimOpacity - dragOffset / screenHeight)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if isVisible {
                Color.black
                    .opacity(Double(currentDimOpacity))
                    .ignoresSafeArea()
                    .onTapGesture {
                        isPresented = false
                    }

                content()
                    .environment(\.gravityImageRevealWindow, revealWindow)
                    .clipShape(
                        CustomCorner(
                            radius: cornerRadius,
                            corners: [.topLeft, .topRight]
                        )
                    )
                    .background(SheetDragGesture(isEnabled: allowsDrag && isPresented, changed: { translation in
                        dragOffset = min(translation, screenHeight * 0.6)
                    }, ended: { translation, velocity in
                        if translation > screenHeight * 0.3 || velocity > 700 {
                            isPresented = false
                        } else {
                            withAnimation(.spring()) { dragOffset = 0 }
                        }
                    }))
                    .offset(y: slideOffset + dragOffset)
            }
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .onChange(of: isPresented) { newValue in
            if newValue {
                openSheet()
            } else if isVisible {
                closeSheet()
            }
        }
    }

    private func openSheet() {
        isVisible = true
        slideOffset = animateEntrance ? screenHeight : 0
        dimOpacity = animateEntrance ? 0 : 0.3
        dragOffset = 0
        guard animateEntrance else { return }

        let start = Date().addingTimeInterval(imagePrerollDelay)
        revealWindow = GravityImageRevealWindow(
            animationStart: start,
            animationEnd: start.addingTimeInterval(customSheetOpenAnimationDuration)
        )

        DispatchQueue.main.asyncAfter(deadline: .now() + imagePrerollDelay) {
            guard isPresented, isVisible else { return }
            withAnimation(.spring()) {
                slideOffset = 0
                dimOpacity = 0.3
            }
        }
    }

    private func closeSheet() {
        onWillDismiss()
        withAnimation(.spring()) {
            slideOffset = screenHeight
            dimOpacity = 0
            dragOffset = 0
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            isVisible = false
            onDismiss()
        }
    }
}

struct CustomCorner: Shape {
    var radius: CGFloat
    var corners: UIRectCorner
    
    func path(in rect: CGRect) -> Path {
        let path = UIBezierPath(
            roundedRect: rect,
            byRoundingCorners: corners,
            cornerRadii: CGSize(width: radius, height: radius)
        )
        return Path(path.cgPath)
    }
}
