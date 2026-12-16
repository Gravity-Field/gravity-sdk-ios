import GravitySDK
import SwiftUI
import UIKit

final class TooltipExampleLog: ObservableObject {
    static let shared = TooltipExampleLog()
    @Published var loads = 0
    @Published var impressions = 0
    @Published var visible = 0
    @Published var closes = 0
    @Published var inlineLoads = 0
    func record(_ event: TrackingEvent) {
        DispatchQueue.main.async {
            switch event {
            case let event as ContentLoadEvent:
                self.loads += 1
                if event.campaign.selector == "inline_widget_qa" { self.inlineLoads += 1 }
            case is ContentImpressionEvent: self.impressions += 1
            case is ContentVisibleImpressionEvent: self.visible += 1
            case is ContentCloseEvent: self.closes += 1
            default: break
            }
        }
    }
}

private enum TooltipExampleConfiguration {
    static var scenario: String { ProcessInfo.processInfo.environment["GRAVITY_TOOLTIP_SCENARIO"] ?? "bottom" }
    static func initializeIfNeeded() {
        guard !GravitySDK.isInitialized,
              let mock = ProcessInfo.processInfo.environment["GRAVITY_TOOLTIP_MOCK_URL"],
              let url = URL(string: mock), ["127.0.0.1", "localhost"].contains(url.host ?? "") else { return }
        GravitySDK.initialize(apiKey: "fixture-key",
            section: "tooltip-" + (ProcessInfo.processInfo.environment["GRAVITY_TOOLTIP_RUN"] ?? "manual"),
            gravityEventCallback: TooltipExampleLog.shared.record, logLevel: .debug)
        TooltipDemoRouting.setProxy(mock)
    }
    static var context: PageContext {
        PageContext(type: .other, data: [], location: "/tooltip/" + scenario)
    }
}

/// Anchor examples keep the ordinary host button as the target in both UI toolkits.
struct TooltipExampleView: View {
    @ObservedObject private var log = TooltipExampleLog.shared
    @State private var outsideTaps = 0
    @State private var dismissal = "none"
    @State private var hostGeneration = 0
    @State private var keyboardText = ""
    private var scenario: String { TooltipExampleConfiguration.scenario }
    var body: some View {
        Group {
            if ProcessInfo.processInfo.environment["GRAVITY_TOOLTIP_HOST"] == "uikit" {
                VStack {
                    TooltipUIKitExample().id(hostGeneration)
                    Button("Recreate host") { hostGeneration += 1 }
                        .accessibilityIdentifier("tooltip.recreate")
                    Text("Host generation: \(hostGeneration)")
                }
            } else {
                VStack {
                    Text("Tooltip anchors").font(.headline)
                    if ProcessInfo.processInfo.environment["GRAVITY_TOOLTIP_LATE_INITIALIZATION"] == "1" {
                        Text("SDK initialized: \(GravitySDK.isInitialized ? "true" : "false")")
                    }
                    Text("Loads: \(log.loads)").accessibilityIdentifier("tooltip.loads")
                    Text("Impressions: \(log.impressions); visible: \(log.visible); closes: \(log.closes)")
                        .font(.caption)
                    GeometryReader { geometry in
                        ScrollView {
                            VStack(alignment: scenario == "flip-left" ? .leading : scenario == "flip-right" ? .trailing : .center, spacing: 0) {
                                Color.clear.frame(height: scenario == "flip" ? max(40, geometry.size.height - 100) : scenario == "flip-top" ? 16 : geometry.size.height * (scenario == "keyboard-late" ? 0.6 : 0.35))
                                GravityAnchorSwiftUIView(selector: "tooltip-" + scenario, pageContext: TooltipExampleConfiguration.context) { onReady in
                                    Button("Show tooltip") {
                                        TooltipExampleConfiguration.initializeIfNeeded()
                                        onReady()
                                    }
                                        .accessibilityIdentifier("tooltip.anchor")
                                        .padding(8)
                                        .background(Color.blue.opacity(0.12))
                                }
                                Color.clear.frame(height: geometry.size.height * 1.5)
                            }
                            .frame(maxWidth: .infinity, alignment: scenario == "flip-left" ? .leading : scenario == "flip-right" ? .trailing : .center)
                        }
                        .accessibilityIdentifier("tooltip.host-scroll")
                    }
                    if scenario.hasPrefix("keyboard") {
                        TextField("Host text input", text: $keyboardText)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityIdentifier("tooltip.keyboard")
                    }
                    Text("Dismissal: \(dismissal)")
                    Button("Dismiss tooltip") {
                        GravitySDK.instance.dismissInApp(contentId: "tooltip-" + scenario) { success in
                            dismissal = success ? "true" : "false"
                        }
                    }.accessibilityIdentifier("tooltip.dismiss")
                    Text("Outside taps: \(outsideTaps)")
                    Button("Outside host action") { outsideTaps += 1 }
                        .accessibilityIdentifier("tooltip.outside")
                    Button("Replace user") {
                        GravitySDK.instance.setUser(userId: "tooltip-replacement", sessionId: "tooltip-replacement-session")
                    }
                    .accessibilityIdentifier("tooltip.user")
                }
                .padding(.horizontal, 12)
                .ignoresSafeArea(scenario == "keyboard-late" ? .keyboard : [], edges: .bottom)
            }
        }
        .preferredColorScheme(ProcessInfo.processInfo.environment["GRAVITY_TOOLTIP_DARK_MODE"] == "1" ? .dark : nil)
    }
}

private struct TooltipUIKitExample: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> TooltipUIKitController { TooltipUIKitController() }
    func updateUIViewController(_ controller: TooltipUIKitController, context: Context) {}
}

private final class TooltipUIKitController: UIViewController {
    private let anchor = GravityAnchorView(selector: "tooltip-" + TooltipExampleConfiguration.scenario)
    private let outsideLabel = UILabel()
    private var outsideTaps = 0
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let title = UILabel()
        title.text = "UIKit tooltip anchor"
        let button = UIButton(type: .system)
        button.setTitle("Show tooltip", for: .normal)
        button.accessibilityIdentifier = "tooltip.anchor"
        button.addAction(UIAction { [weak self] _ in self?.anchor.onReady() }, for: .touchUpInside)
        anchor.initialize(pageContext: TooltipExampleConfiguration.context)
        anchor.addSubview(button)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.leadingAnchor.constraint(equalTo: anchor.leadingAnchor, constant: 8),
            button.trailingAnchor.constraint(equalTo: anchor.trailingAnchor, constant: -8),
            button.topAnchor.constraint(equalTo: anchor.topAnchor, constant: 8),
            button.bottomAnchor.constraint(equalTo: anchor.bottomAnchor, constant: -8),
        ])
        outsideLabel.text = "Outside taps: 0"
        let outside = UIButton(type: .system)
        outside.setTitle("Outside host action", for: .normal)
        outside.accessibilityIdentifier = "tooltip.outside"
        outside.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            outsideTaps += 1
            outsideLabel.text = "Outside taps: \(outsideTaps)"
        }, for: .touchUpInside)
        let user = UIButton(type: .system)
        user.setTitle("Replace user", for: .normal)
        user.accessibilityIdentifier = "tooltip.user"
        user.addAction(UIAction { _ in
            GravitySDK.instance.setUser(userId: "tooltip-replacement", sessionId: "tooltip-replacement-session")
        }, for: .touchUpInside)
        for item in [title, anchor, outsideLabel, outside, user] {
            item.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(item)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 20),
            title.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            anchor.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            anchor.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor, constant: -40),
            outsideLabel.bottomAnchor.constraint(equalTo: outside.topAnchor, constant: -8),
            outsideLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            outside.bottomAnchor.constraint(equalTo: user.topAnchor, constant: -8),
            outside.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            user.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            user.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        ])
    }
}
