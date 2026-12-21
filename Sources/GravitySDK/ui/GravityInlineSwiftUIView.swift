import SwiftUI
import UIKit

private final class PresentingViewControllerHolder {
    weak var viewController: UIViewController?
}

private final class InlinePageContextHolder {
    var latest: PageContext?
    var latestSelector: String?
    var latestPlaceholderId: String??
    /// Set once rules change; onChange actions see the previous view's properties.
    var latestRules: [RtRule]??
    var onLoaded: (() -> Void)?
}

public struct GravityInlineSwiftUIView: View {
    let selector: String
    let pageContext: PageContext
    let loader: AnyView?
    public var placeholderId: String? = nil
    /// Height of this placement in points instead of the campaign height; also reserved while the
    /// content loads. A placement without content still collapses to zero.
    public var contentHeight: CGFloat? = nil
    /// Called on the main thread each time this placement has loaded content to show.
    public var onLoaded: (() -> Void)? = nil
    let rules: [RtRule]?

    /// - Parameter rules: Recommendation rules sent with the content request, for
    ///   example the catalog filters the user applied. Changing them reloads the content.
    public init(selector: String, pageContext: PageContext, rules: [RtRule]? = nil) {
        self.selector = selector
        self.pageContext = pageContext
        self.loader = nil
        self.rules = rules
    }

    public init<Loader: View>(
        selector: String,
        pageContext: PageContext,
        rules: [RtRule]? = nil,
        @ViewBuilder loader: () -> Loader
    ) {
        self.selector = selector
        self.pageContext = pageContext
        self.loader = AnyView(loader())
        self.rules = rules
    }

    @StateObject private var contentState = InlineContentState<Campaign>()
    @State private var pageContextHolder = InlinePageContextHolder()
    private var campaign: Campaign? { contentState.value }
    private var placementHeight: CGFloat? {
        guard let contentHeight else { return contentState.height }
        // Only a finished load without content collapses the placement.
        let isEmpty = !isLoading && contentState.openingID != nil
            && campaign?.firstInlineRootContent(placeholderId: placeholderId) == nil
        return isEmpty ? 0 : contentHeight
    }
    private var isLoading: Bool { contentState.isLoading }
    @State private var presentingViewControllerHolder = PresentingViewControllerHolder()

    private var style: Style? {
        guard let campaign = campaign,
            let content = campaign.firstInlineRootContent(placeholderId: placeholderId)
        else { return nil }
        return content.variables?.frameUI?.container.style
    }

    private var horizontalAlignment: HorizontalAlignment {
        style?.contentAlignment?.toHorizontalAlignment() ?? .center
    }

    private var verticalAlignment: Alignment {
        style?.verticalAlignment?.toAlignment() ?? .top
    }

    public var body: some View {
        // A running load reports to the latest closure of the host.
        let _ = pageContextHolder.onLoaded = onLoaded
        Group {
            if isLoading, let loader = loader {
                loader
            } else if let campaign = campaign,
                let content = campaign.firstInlineRootContent(placeholderId: placeholderId)
            {
                ContentVisibilityTracker(content: content, campaign: campaign, openingId: contentState.openingID,
                                         firstVisible: contentState.markVisible) {
                    VStack(alignment: horizontalAlignment) {
                        GravityElements(
                            content: content,
                            campaign: campaign,
                            onClickCallback: { [openingID = contentState.openingID] onClickModel in
                                guard contentState.isCurrent(openingID: openingID) else { return }
                                guard
                                    let viewController =
                                        presentingViewControllerHolder.viewController
                                else {
                                    return
                                }
                                GravitySDK.instance.onClickHandler(
                                    onClickModel: onClickModel,
                                    content: content,
                                    campaign: campaign,
                                    viewController: viewController,
                                    pageContext: contentState.pageContext
                                )
                            }
                        )
                        .environment(\.gravityContentIsCurrent, ContentCurrentCheck(loadID: contentState.openingID) {
                            [openingID = contentState.openingID] in
                            contentState.isCurrent(openingID: openingID)
                        })
                    }
                }
                .applyIf(style?.layoutWidth == .matchParent) {
                    $0.frame(maxWidth: .infinity)
                }
                .applyIf(style?.padding != nil) {
                    $0.padding(
                        .init(
                            top: style!.padding!.top,
                            leading: style!.padding!.left,
                            bottom: style!.padding!.bottom,
                            trailing: style!.padding!.right
                        )
                    )
                }
                .background(
                    GravityBackgroundView(
                        backgroundColor: style?.backgroundColor,
                        backgroundImage: style?.backgroundImage,
                        backgroundFit: style?.backgroundFit
                    )
                )
                .applyIf(style?.cornerRadius != nil) {
                    $0.clipShape(
                        RoundedRectangle(cornerRadius: style!.cornerRadius!)
                    )
                }
                .applyIf(style?.margin != nil) {
                    $0.padding(
                        .init(
                            top: style!.margin!.top,
                            leading: style!.margin!.left,
                            bottom: style!.margin!.bottom,
                            trailing: style!.margin!.right
                        )
                    )
                }
                .onAppear { [openingID = contentState.openingID] in
                    guard contentState.markImpressed(openingID: openingID) else { return }
                    sendImpression(content: content, campaign: campaign)
                }
                .id(contentState.openingID)
            } else {
                Color.clear
            }
        }
        .applyIf(placementHeight != nil) {
            $0.forceFrame(height: placementHeight!, alignment: verticalAlignment)
        }
        .background(InlinePlacementLifecycle(onMount: {
            contentState.appear()
            loadContent()
        }, onUnmount: { contentState.disappear() }))
        .onReceive(contentState.reloadRequested) { loadContent() }
        .onChange(of: pageContext) { newContext in
            pageContextHolder.latest = newContext
            contentState.pageContextChanged()
            loadContent()
        }
        .onChange(of: selector) { newSelector in
            pageContextHolder.latestSelector = newSelector
            contentState.clear()
            loadContent()
        }
        .onChange(of: placeholderId) { newID in
            pageContextHolder.latestPlaceholderId = .some(newID)
            contentState.clear()
            loadContent()
        }
        .onChange(of: rules) { newRules in
            pageContextHolder.latestRules = .some(newRules)
            contentState.clear()
            loadContent()
        }
        .background(
            ViewControllerResolver { viewController in
                presentingViewControllerHolder.viewController = viewController
            }
        )
    }

    private func loadContent() {
        guard let load = contentState.begin() else { return }
        let sdk = GravitySDK.instance
        let placeholderId = pageContextHolder.latestPlaceholderId ?? self.placeholderId
        let rules = pageContextHolder.latestRules ?? self.rules
        let selector = pageContextHolder.latestSelector ?? self.selector
        let loadPageContext = pageContextHolder.latest ?? pageContext
        let task = Task {
            let result = await sdk.getContentBySelector(
                selector: selector, pageContext: loadPageContext, rules: rules, forInlinePlacement: true, expectedGeneration: load.generation, placeholderId: placeholderId)
            await MainActor.run {
                let campaign = result?.data.first
                let content = campaign?.firstInlineRootContent(placeholderId: placeholderId)
                let backendHeight = content?.variables?.frameUI?.container.style?.size?.height
                let height: CGFloat? = content == nil ? 0 : backendHeight.map { CGFloat($0) }
                if contentState.complete(load, value: campaign, height: height, pageContext: loadPageContext) {
                    loadContent()
                } else if content != nil, contentState.isCurrent(load) {
                    pageContextHolder.onLoaded?()
                }
            }
        }
        contentState.attach(task, to: load)
    }

    private func sendImpression(content: CampaignContent, campaign: Campaign) {
        ContentEventService.instance.sendContentImpression(content, campaign)
    }
}

private struct ViewControllerResolver: UIViewControllerRepresentable {
    let onResolve: (UIViewController) -> Void

    func makeUIViewController(context: Context) -> ResolverViewController {
        ResolverViewController(onResolve: onResolve)
    }

    func updateUIViewController(
        _ uiViewController: ResolverViewController,
        context: Context
    ) {
        uiViewController.onResolve = onResolve
        uiViewController.resolveIfNeeded()
    }
}

private final class ResolverViewController: UIViewController {
    var onResolve: (UIViewController) -> Void

    init(onResolve: @escaping (UIViewController) -> Void) {
        self.onResolve = onResolve
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        resolveIfNeeded()
    }

    func resolveIfNeeded() {
        if let parent = parent {
            onResolve(parent)
        }
    }
}


