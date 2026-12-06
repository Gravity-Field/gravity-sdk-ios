import SwiftUI

struct GravityModalContent: View {
    var formOpening: FormOpening? = nil
    let content: CampaignContent
    let campaign: Campaign
    let impressionSession: ModalImpressionSession
    let onClickCallback: (OnClickModel) -> Void
    let onDismiss: () -> Void
    var item: Item? = nil

    @State private var hasSentImpression = false
    @State private var contentHeight: CGFloat = 0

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

    private var verticalAlignment: Alignment {
        style?.verticalAlignment?.toAlignment() ?? .top
    }

    private var close: Close? {
        frameUi?.close
    }

    var body: some View {
        GeometryReader { viewport in
            ZStack {
                Color.black.opacity(0.5)
                    .edgesIgnoringSafeArea(.all)
                    .onTapGesture {
                        onDismiss()
                    }
                ModalContentVisibilityTracker(session: impressionSession) {
                    ZStack {
                        GeometryReader { geometry in
                            ScrollView {
                                VStack(alignment: horizontalAlignment) {
                                    GravityElements(
                                        content: content,
                                        campaign: campaign,
                                        onClickCallback: onClickCallback,
                                        item: item
                                    )
                                }
                                .applyIf(padding != nil) {
                                    $0.padding(
                                        .init(
                                            top: padding!.top,
                                            leading: padding!.left,
                                            bottom: padding!.bottom,
                                            trailing: padding!.right
                                        )
                                    )
                                }
                                .frame(maxWidth: .infinity, alignment: verticalAlignment)
                                .background(
                                    GeometryReader { innerGeometry in
                                        Color.clear
                                            .onAppear {
                                                contentHeight =
                                                    innerGeometry.size.height
                                            }
                                            .onChange(of: innerGeometry.size.height) {
                                                newHeight in
                                                contentHeight = newHeight
                                            }
                                    }
                                )
                            }
                            .accessibilityIdentifier("gravity.form.scroll")
                        }
                    }
                    .background(
                        GravityBackgroundView(
                            backgroundColor: style?.backgroundColor ?? Color(.systemBackground),
                            backgroundImage: style?.backgroundImage,
                            backgroundFit: style?.backgroundFit
                        )
                    )
                    .clipShape(
                        RoundedRectangle(cornerRadius: style?.cornerRadius ?? 0)
                    )
                    .overlay(
                        Group {
                            if let close = close {
                                CloseButton(close: close, onClickCallback: onClickCallback)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                    )
                }
                .frame(width: max(0, viewport.size.width - 48))
                .frame(
                    height: min(contentHeight, (formOpening?.session.hasFormElements == true ? viewport.size.height : UIScreen.main.bounds.height) * 0.8)
                )
            }
        }
        .onAppear {
                formOpening?.appeared = true
            guard !hasSentImpression else { return }
            hasSentImpression = true
            ContentEventService.instance.sendContentImpression(content, campaign)
        }
        .environment(\.gravityFormOpening, formOpening)
    }
}
