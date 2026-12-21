import Combine
import SwiftUI
import UIKit

public class GravityInlineView: UIView {

    @IBInspectable public var selector: String = "" {
        didSet { pageContextProvider.provide(selector: selector) }
    }

    private var hostingController: UIHostingController<GravityInlineContentView>?
    private let pageContextProvider = PageContextProvider()
    private var heightConstraint: NSLayoutConstraint?
    private var loader: AnyView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupConstraints()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupConstraints()
    }

    /// Local root selector. Changing it reloads this placement.
    @IBInspectable public var placeholderId: String? {
        get { pageContextProvider.placeholderId }
        set { pageContextProvider.provide(placeholderId: newValue) }
    }

    /// Recommendation rules sent with the request. Changing them reloads the content.
    public var rules: [RtRule]? {
        get { pageContextProvider.rules }
        set { pageContextProvider.provide(rules: newValue) }
    }

    /// Height of this placement in points instead of the campaign height; also reserved while the
    /// content loads. A placement without content still collapses to zero.
    public var contentHeight: CGFloat? {
        get { pageContextProvider.contentHeight }
        set {
            pageContextProvider.provide(contentHeight: newValue)
            // The first layout, for example of a table cell, comes before the content view renders.
            guard hostingController == nil else { return }
            heightConstraint?.constant = newValue ?? 0
            invalidateIntrinsicContentSize()
        }
    }

    /// Called on the main thread each time this placement has loaded content to show.
    public var onLoaded: (() -> Void)?

    public convenience init(selector: String, rules: [RtRule]? = nil) {
        self.init(frame: .zero)
        self.selector = selector
        self.rules = rules
    }

    public func initialize(pageContext: PageContext) {
        setupHostingIfNeeded()
        pageContextProvider.provide(pageContext)
    }

    public func initialize<Loader: View>(
        pageContext: PageContext,
        @ViewBuilder loader: () -> Loader
    ) {
        self.loader = AnyView(loader())
        setupHostingIfNeeded()
        pageContextProvider.provide(pageContext)
    }

    override public var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: heightConstraint?.constant ?? 0)
    }

    private func setupConstraints() {
        let heightConstraint = heightAnchor.constraint(equalToConstant: 0)
        heightConstraint.priority = .defaultHigh
        heightConstraint.isActive = true
        self.heightConstraint = heightConstraint
    }

    private func setupHostingIfNeeded() {
        guard hostingController == nil else { return }
        pageContextProvider.provide(selector: selector)

        let contentView = GravityInlineContentView(
            pageContextProvider: pageContextProvider,
            loader: loader,
            presentingViewController: { [weak self] in
                self?.findPresentingViewController()
            },
            changeHeight: { [weak self] height in
                guard let self else { return }
                self.heightConstraint?.constant = height
                self.invalidateIntrinsicContentSize()
                self.updateParentTableView()
            },
            onLoaded: { [weak self] in self?.onLoaded?() }
        )
        let hosting = UIHostingController(rootView: contentView)
        hosting.view.backgroundColor = .clear
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: topAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        self.hostingController = hosting
    }

    private func updateParentTableView() {
        var view: UIView? = superview
        while view != nil {
            if let tableView = view as? UITableView {
                guard tableView.window != nil else { return }
                tableView.beginUpdates()
                tableView.endUpdates()
                return
            }
            view = view?.superview
        }
    }
}


internal class PageContextProvider: ObservableObject {
    @Published private(set) var selector: String = ""
    @Published var pageContext: PageContext?
    @Published private(set) var rules: [RtRule]?

    @Published private(set) var placeholderId: String?
    @Published private(set) var contentHeight: CGFloat?

    func provide(contentHeight: CGFloat?) {
        guard self.contentHeight != contentHeight else { return }
        self.contentHeight = contentHeight
    }

    func provide(placeholderId: String?) {
        guard self.placeholderId != placeholderId else { return }
        self.placeholderId = placeholderId
    }

    func provide(selector: String) {
        guard self.selector != selector else { return }
        self.selector = selector
    }

    func provide(_ pageContext: PageContext) {
        guard self.pageContext != pageContext else { return }
        self.pageContext = pageContext
    }

    func provide(rules: [RtRule]?) {
        guard self.rules != rules else { return }
        self.rules = rules
    }
}

private struct GravityInlineContentView: View {
    @ObservedObject var pageContextProvider: PageContextProvider
    let loader: AnyView?
    let presentingViewController: () -> UIViewController?
    let changeHeight: (CGFloat) -> Void
    let onLoaded: () -> Void

    @StateObject private var contentState = InlineContentState<Campaign>()
    private var campaign: Campaign? { contentState.value }
    private var isLoading: Bool { contentState.isLoading }

    private var style: Style? {
        guard let campaign = campaign,
              let content = campaign.firstInlineRootContent(placeholderId: pageContextProvider.placeholderId)
        else { return nil }
        return content.variables?.frameUI?.container.style
    }

    private var horizontalAlignment: HorizontalAlignment {
        style?.contentAlignment?.toHorizontalAlignment() ?? .center
    }

    private var verticalAlignment: Alignment {
        style?.verticalAlignment?.toAlignment() ?? .top
    }

    var body: some View {
        Group {
            if isLoading, let loader = loader {
                loader
            } else if let campaign = campaign,
               let content = campaign.firstInlineRootContent(placeholderId: pageContextProvider.placeholderId)
            {
                ContentVisibilityTracker(content: content, campaign: campaign, openingId: contentState.openingID,
                                         firstVisible: contentState.markVisible) {
                    VStack(alignment: horizontalAlignment) {
                        GravityElements(
                            content: content,
                            campaign: campaign,
                            onClickCallback: { [openingID = contentState.openingID] onClickModel in
                                guard contentState.isCurrent(openingID: openingID) else { return }
                                guard let viewController = presentingViewController() else {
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
                        .environment(\.gravityContentIsCurrent, { [openingID = contentState.openingID] in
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
                .frame(maxHeight: .infinity, alignment: verticalAlignment)
                .id(contentState.openingID)
            } else {
                Color.clear
            }
        }
        .onReceive(contentState.$height) { height in
            if let height, pageContextProvider.contentHeight == nil { changeHeight(height) }
        }
        .onReceive(
            Publishers.CombineLatest4(pageContextProvider.$contentHeight, contentState.$isLoading, contentState.$value, contentState.$openingID)
                .map { requested, isLoading, campaign, openingID -> CGFloat? in
                    // Only a finished load without content collapses the placement.
                    let isEmpty = !isLoading && openingID != nil
                        && campaign?.firstInlineRootContent(placeholderId: pageContextProvider.placeholderId) == nil
                    return requested.map { isEmpty ? 0 : $0 }
                }
                .removeDuplicates()
        ) { height in
            if let height { changeHeight(height) }
        }
        .onReceive(pageContextProvider.$contentHeight.dropFirst()) { requested in
            if requested == nil { changeHeight(contentState.height ?? 0) }
        }
        .background(InlinePlacementLifecycle(onMount: {
            contentState.appear()
            if let pageContext = pageContextProvider.pageContext {
                loadContent(pageContext: pageContext, rules: pageContextProvider.rules)
            }
        }, onUnmount: { contentState.disappear() }))
        .onReceive(contentState.reloadRequested) {
            if let pageContext = pageContextProvider.pageContext {
                loadContent(pageContext: pageContext, rules: pageContextProvider.rules)
            }
        }
        .onReceive(pageContextProvider.$pageContext.dropFirst()) { newContext in
            if let pageContext = newContext {
                contentState.pageContextChanged()
                loadContent(pageContext: pageContext, rules: pageContextProvider.rules)
            }
        }
        .onReceive(pageContextProvider.$selector.dropFirst()) { selector in
            contentState.clear()
            if let pageContext = pageContextProvider.pageContext {
                loadContent(pageContext: pageContext, rules: pageContextProvider.rules, selector: selector)
            }
        }
        .onReceive(pageContextProvider.$placeholderId.dropFirst()) { newID in
            contentState.clear()
            if let pageContext = pageContextProvider.pageContext {
                loadContent(pageContext: pageContext, rules: pageContextProvider.rules, placeholderId: .some(newID))
            }
        }
        .onReceive(pageContextProvider.$rules.dropFirst()) { newRules in
            // New filters make the shown content stale, unlike a new page context.
            // Published emits before the property changes, so use the emitted value.
            contentState.clear()
            if let pageContext = pageContextProvider.pageContext {
                loadContent(pageContext: pageContext, rules: newRules)
            }
        }
    }

    private func loadContent(pageContext: PageContext, rules: [RtRule]?, selector: String? = nil, placeholderId: String?? = nil) {
        let placeholderId = placeholderId ?? pageContextProvider.placeholderId
        let selector = selector ?? pageContextProvider.selector
        guard let load = contentState.begin() else { return }
        let sdk = GravitySDK.instance
        let task = Task {
            let result = await sdk.getContentBySelector(
                selector: selector, pageContext: pageContext, rules: rules, forInlinePlacement: true, expectedGeneration: load.generation, placeholderId: placeholderId)
            await MainActor.run {
                let campaign = result?.data.first
                let content = campaign?.firstInlineRootContent(placeholderId: placeholderId)
                let backendHeight = content?.variables?.frameUI?.container.style?.size?.height
                let height: CGFloat? = content == nil ? 0 : backendHeight.map { CGFloat($0) }
                if contentState.complete(load, value: campaign, height: height, pageContext: pageContext) {
                    loadContent(pageContext: pageContextProvider.pageContext ?? pageContext,
                                rules: pageContextProvider.rules)
                } else if content != nil, contentState.isCurrent(load) {
                    onLoaded()
                }
            }
        }
        contentState.attach(task, to: load)
    }

    private func sendImpression(content: CampaignContent, campaign: Campaign) {
        ContentEventService.instance.sendContentImpression(content, campaign)
    }
}

extension UIView {
    func findPresentingViewController() -> UIViewController? {
        var responder: UIResponder? = self
        while let current = responder {
            if let viewController = current as? UIViewController {
                return viewController
            }
            responder = current.next
        }
        return nil
    }
}
