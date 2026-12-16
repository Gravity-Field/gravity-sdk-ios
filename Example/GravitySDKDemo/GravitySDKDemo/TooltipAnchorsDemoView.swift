import GravitySDK
import SwiftUI
import UIKit

struct TooltipAnchorsDemoView: View {
    private let homepage = PageContext(type: .homepage, data: [], location: "homepage")
    @ObservedObject private var log = TooltipExampleLog.shared
    @State private var hasInlineLoaded = false
    private static let featuredCases = ["Duplicate selector", "RTL alignment", "Presentation lock"]
    private static func featuredTitle(_ name: String) -> String {
        switch name {
        case "Duplicate selector": return "Two anchors · same selector"
        case "RTL alignment": return "RTL · start/end mirroring"
        default: return "Presentation lock · request counts"
        }
    }
    private static func featuredHint(_ name: String) -> String {
        switch name {
        case "Duplicate selector": return "First visible target; hide and restore the bound target."
        case "RTL alignment": return "Toggle direction while the tooltip is open."
        default: return "Zero requests while locked; one request after unlock."
        }
    }
    var body: some View {
        List {
            Section("Binding, RTL & presentation lock") {
                ForEach(Self.featuredCases, id: \.self) { name in
                    NavigationLink { TooltipLocalDemoView(scenario: name) } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(Self.featuredTitle(name))
                            Text(Self.featuredHint(name)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier(name)
                    .accessibilityLabel(Self.featuredTitle(name))
                    .accessibilityHint(Self.featuredHint(name))
                }
            }
            Section("Real campaign · homepage") {
                Text("The inline campaign loads first; its load callback and rendered size make anchor_test ready.")
                    .font(.caption)
                if ProcessInfo.processInfo.environment["GRAVITY_DEMO_API_KEY"] != nil {
                  GravityAnchorSwiftUIView(selector: "anchor_test", pageContext: homepage) { onReady in
                    GravityInlineSwiftUIView(selector: "inline_widget_qa", pageContext: homepage)
                        .background(GeometryReader { geometry in
                            Color.clear.onAppear { if hasInlineLoaded && geometry.size.height > 1 { onReady() } }
                                .onChange(of: geometry.size.height) { height in if hasInlineLoaded && height > 1 { onReady() } }
                                .onReceive(log.$inlineLoads) { count in
                                    guard count > 0 else { return }
                                    hasInlineLoaded = true
                                    if geometry.size.height > 1 { onReady() }
                                }
                        })
                }
                .accessibilityIdentifier("tooltip.real-anchor")
                } else {
                    Text("Real campaign needs the local demo key and section.").font(.caption)
                }
            }
            Section("Offline cases · bundled JSON") {
                Text("Each case runs against an in-app loopback server. Return here to restore the demo backend.")
                    .font(.caption)
                ForEach(TooltipLocalDemoView.cases.filter { !Self.featuredCases.contains($0) }, id: \.self) { name in
                    NavigationLink(name) { TooltipLocalDemoView(scenario: name) }
                }
            }
        }
        .navigationTitle("Tooltip & anchors")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct TooltipLocalDemoView: View {
    static let cases = ["Top edge", "Bottom edge", "Left edge", "Right edge", "Long text", "Scrolling list", "Remove anchor", "Rotation", "Queued second selector", "Same anchor replacement", "Tap body", "Escape and backdrop", "Duplicate selector", "RTL alignment", "Presentation lock", "Keyboard"]
    let scenario: String
    @State private var server: TooltipDemoServer?
    @State private var previousProxy: String?
    @State private var isVisible = false
    @State private var ready = false
    @State private var removed = false
    @State private var rtl = false
    @State private var locked = false
    @State private var firstHidden = false
    @State private var chooseCount = 0
    @State private var keyboardText = ""
    @State private var presenter = TooltipDemoPresenter()
    @ObservedObject private var log = TooltipExampleLog.shared
    @State private var status = "Starting offline fixture…"
    private var selector: String { "local-" + scenario.lowercased().replacingOccurrences(of: " ", with: "-") }

    private func anchor(_ selector: String, label: String = "Show tooltip") -> some View {
        GravityAnchorSwiftUIView(selector: selector,
            pageContext: PageContext(type: .homepage, data: [], location: "homepage")) { onReady in
            Button(label) { onReady() }
                .padding(10).background(Color.blue.opacity(0.15)).cornerRadius(8)
                .accessibilityIdentifier(selector)
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            Text(status).font(.caption)
            Text("Impressions: \(log.impressions) · visible: \(log.visible) · closes: \(log.closes)").font(.caption2)
            Text("/choose for this selector: \(chooseCount)").font(.caption2).accessibilityIdentifier("tooltip.choose-count")
            Text(scenario == "Duplicate selector" ? "Request the shared selector, then hide and restore the first target." : "Tap Show tooltip. Try its close button and an outside tap.").font(.caption)
            if ready {
                if scenario == "Scrolling list" {
                    ScrollView {
                        VStack(spacing: 18) {
                            anchor(selector)
                            ForEach(0..<35) { index in Text("Scroll row \(index + 1)").frame(maxWidth: .infinity).padding(8) }
                        }
                    }.accessibilityIdentifier("tooltip.local-scroll")
                } else if scenario == "Duplicate selector" {
                    Text("Both targets use local-duplicate-selector. A request chooses the first visible target. Once attached, hiding that target hides the tooltip; it does not move to the other one.").font(.caption)
                    DuplicateTooltipTargets(selector: selector, firstHidden: firstHidden)
                        .frame(minHeight: 220, maxHeight: .infinity)
                    Toggle("Hide first anchor", isOn: $firstHidden)
                    Button("Request shared selector") { presenter.request(selector) }
                } else {
                    GeometryReader { geometry in
                        ZStack {
                            Color.clear
                            if !removed {
                                anchor(selector)
                                    .position(x: scenario == "Left edge" ? 65 : scenario == "Right edge" ? geometry.size.width - 65 : geometry.size.width / 2,
                                              y: scenario == "Top edge" ? 22 : scenario == "Bottom edge" ? geometry.size.height - 22 : geometry.size.height / 2)
                            }
                        }
                    }
                }
                if scenario == "Remove anchor" {
                    Button(removed ? "Restore anchor" : "Remove anchor in 2 seconds") {
                        if removed { removed = false }
                        else { Task { try? await Task.sleep(nanoseconds: 2_000_000_000); removed = true } }
                    }
                }
                if scenario == "Queued second selector" {
                    anchor("local-second", label: "Queue second selector")
                    Text("The second tooltip waits until the first closes.").font(.caption)
                }
                if scenario == "Same anchor replacement" {
                    Button("Request replacement on same anchor") { presenter.request(selector) }
                }
                if scenario == "Escape and backdrop" {
                    Text("Press Escape, or use VoiceOver escape. Both close before navigation.").font(.caption)
                }
                if scenario == "RTL alignment" {
                    Text("Logical alignment is start: LTR uses start; RTL mirrors it to end. Toggle with the tooltip open.").font(.caption)
                    Toggle("Right-to-left layout", isOn: $rtl)
                }
                if scenario == "Presentation lock" {
                    Toggle("Presentation locked", isOn: $locked).onChange(of: locked) { value in
                        if value { GravitySDK.instance.lockPresentation() }
                        else { GravitySDK.instance.unlockPresentation() }
                    }
                    Button("Request now") { presenter.request(selector) }
                    Text("Lock and tap Request now: the counter stays at zero. Unlock: exactly one request and the tooltip appears.").font(.caption)
                }
                if scenario == "Keyboard" {
                    TextField("Focus to show keyboard", text: $keyboardText)
                        .textFieldStyle(.roundedBorder).accessibilityIdentifier("tooltip.local-keyboard")
                }
                if scenario == "Rotation" { Text("Rotate the simulator with the tooltip open.").font(.caption) }
                Button("Dismiss via SDK") { GravitySDK.instance.dismissInApp(contentId: selector) { success in status = "dismissInApp: \(success)" } }
                Button("Outside host action") { status = "Outside host action received" }
            }
        }
        .padding(.horizontal, 8)
        .environment(\.layoutDirection, rtl ? .rightToLeft : .leftToRight)
        .background(TooltipDemoPresenterLocator(presenter: presenter).frame(width: 0, height: 0))
        .background(TooltipLocalLifecycle(appeared: { isVisible = true }, leaving: stopFixture)
            .frame(width: 0, height: 0))
        .navigationTitle(scenario).navigationBarTitleDisplayMode(.inline)
        .task(id: isVisible) {
            // Wait until navigation has covered the real anchor before changing its route.
            guard isVisible, server == nil else { return }
            do {
                let requestedSelector = selector
                let server = try TooltipDemoServer(chooseCountDidChange: { selected, count in
                    guard selected == requestedSelector else { return }
                    DispatchQueue.main.async { chooseCount = count }
                })
                let url = try await server.start()
                guard !Task.isCancelled, isVisible else { server.stop(); return }
                self.server = server
                previousProxy = TooltipDemoRouting.proxyURL
                log.loads = 0; log.impressions = 0; log.visible = 0; log.closes = 0
                TooltipDemoRouting.setProxy(url)
                presenter.isActive = true
                chooseCount = 0
                status = "Offline · \(scenario)"; ready = true
            } catch { status = "Fixture failed: \(error.localizedDescription)" }
        }
        .onDisappear(perform: stopFixture)
    }

    private func stopFixture() {
        isVisible = false
        presenter.isActive = false
        ready = false
        guard let server else { return }
        GravitySDK.instance.dismissInApp(contentId: selector)
        GravitySDK.instance.dismissInApp(contentId: "local-second")
        GravitySDK.instance.dismissInApp(contentId: "local-replacement")
        GravitySDK.instance.unlockPresentation()
        // Restore before the real anchor becomes visible during the pop transition.
        TooltipDemoRouting.setProxy(previousProxy)
        server.stop(); self.server = nil
    }
}

private struct TooltipLocalLifecycle: UIViewControllerRepresentable {
    let appeared: () -> Void
    let leaving: () -> Void
    func makeUIViewController(context: Context) -> Observer { Observer() }
    func updateUIViewController(_ controller: Observer, context: Context) {
        controller.appeared = appeared; controller.leaving = leaving
    }
    final class Observer: UIViewController {
        var appeared: (() -> Void)?
        var leaving: (() -> Void)?
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); appeared?() }
        override func viewWillDisappear(_ animated: Bool) { leaving?(); super.viewWillDisappear(animated) }
    }
}

private final class TooltipDemoPresenter {
    weak var controller: UIViewController?
    var isActive = false
    func request(_ selector: String) {
        guard let controller, isActive else { return }
        Task {
            guard isActive else { return }
            await GravitySDK.instance.fetchAnchorContent(selector: selector,
                pageContext: PageContext(type: .homepage, data: [], location: "homepage"), viewController: controller)
        }
    }
}
private struct TooltipDemoPresenterLocator: UIViewControllerRepresentable {
    let presenter: TooltipDemoPresenter
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }
    func updateUIViewController(_ controller: UIViewController, context: Context) {
        DispatchQueue.main.async { presenter.controller = controller.parent ?? controller }
    }
}

private struct DuplicateTooltipTargets: UIViewRepresentable {
    let selector: String
    let firstHidden: Bool
    func makeUIView(context: Context) -> DuplicateTooltipTargetsView { DuplicateTooltipTargetsView(selector: selector) }
    func updateUIView(_ view: DuplicateTooltipTargetsView, context: Context) { view.first.isHidden = firstHidden }
}

private final class DuplicateTooltipTargetsView: UIView {
    let first: GravityAnchorView
    private let second: GravityAnchorView
    init(selector: String) {
        first = GravityAnchorView(selector: selector); second = GravityAnchorView(selector: selector)
        super.init(frame: .zero)
        for (anchor, text, id, offset) in [(first, "First anchor · shared selector", "tooltip.duplicate.first", CGFloat(-70)),
                                         (second, "Second anchor · same selector", "tooltip.duplicate.second", CGFloat(70))] {
            anchor.initialize(pageContext: PageContext(type: .homepage, data: [], location: "homepage"))
            anchor.translatesAutoresizingMaskIntoConstraints = false
            anchor.backgroundColor = UIColor.systemBlue.withAlphaComponent(0.12)
            anchor.layer.cornerRadius = 8
            anchor.isAccessibilityElement = true; anchor.accessibilityLabel = text; anchor.accessibilityIdentifier = id
            addSubview(anchor)
            let label = UILabel(); label.text = text; label.textAlignment = .center
            label.font = .preferredFont(forTextStyle: .body); label.numberOfLines = 2
            label.translatesAutoresizingMaskIntoConstraints = false; label.isAccessibilityElement = false
            anchor.addSubview(label)
            NSLayoutConstraint.activate([
                anchor.centerXAnchor.constraint(equalTo: centerXAnchor),
                anchor.centerYAnchor.constraint(equalTo: centerYAnchor, constant: offset),
                anchor.widthAnchor.constraint(equalToConstant: 250), anchor.heightAnchor.constraint(equalToConstant: 54),
                label.leadingAnchor.constraint(equalTo: anchor.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: anchor.trailingAnchor, constant: -8),
                label.centerYAnchor.constraint(equalTo: anchor.centerYAnchor)
            ])
        }
    }
    required init?(coder: NSCoder) { fatalError("Use init(selector:)") }
}
