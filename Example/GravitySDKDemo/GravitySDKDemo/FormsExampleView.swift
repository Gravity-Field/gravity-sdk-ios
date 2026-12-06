import GravitySDK
import SwiftUI
import UIKit

final class FormExampleLog: ObservableObject {
    static let shared = FormExampleLog()
    @Published var messages: [String] = []
    @Published var pending = 0
    func record(_ event: TrackingEvent) {
        DispatchQueue.main.async {
            self.messages.append(String(describing: type(of: event)))
        }
    }
}
private final class FormPresenter {
    weak var controller: UIViewController?
    var started = false
    func show(_ method: String, flow: String) {
        guard let controller else { return }
        let run = ProcessInfo.processInfo.environment["GRAVITY_FORM_RUN"] ?? "manual"
        GravitySDK.instance.trackView(
            pageContext: PageContext(
                type: .other, data: [],
                location: "/forms/\(method)/\(flow)?run=\(run)"), viewController: controller)
    }
}
private struct FormPresenterLocator: UIViewControllerRepresentable {
    let presenter: FormPresenter
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }
    func updateUIViewController(_ controller: UIViewController, context: Context) {
        DispatchQueue.main.async {
            presenter.controller = controller.parent ?? controller
            let env = ProcessInfo.processInfo.environment
            if !presenter.started, let method = env["GRAVITY_FORM_METHOD"] {
                presenter.started = true
                presenter.show(method, flow: env["GRAVITY_FORM_FLOW"] ?? "none")
            }
        }
    }
}

struct FormsExampleView: View {
    @ObservedObject private var log = FormExampleLog.shared
    @State private var presenter = FormPresenter()
    var body: some View {
        Group {
            if ProcessInfo.processInfo.environment["GRAVITY_FORM_METHOD"] == "inline" {
                GravityInlineSwiftUIView(
                    selector: "forms",
                    pageContext: PageContext(
                        type: .other, data: [],
                        location: "/forms/inline/none?run="
                            + (ProcessInfo.processInfo.environment["GRAVITY_FORM_RUN"] ?? "manual")))
            } else if ProcessInfo.processInfo.environment["GRAVITY_FORM_HOST"] == "uikit" {
                FormsUIKitExamples()
            } else {
                VStack(spacing: 16) {
                    Text("In-app forms").font(.title)
                    ForEach(["modal", "bottom-sheet", "full-screen"], id: \.self) { method in
                        Button(method) { presenter.show(method, flow: "none") }
                    }
                    FormExampleControls()
                    ForEach(Array(log.messages.suffix(4).enumerated()), id: \.offset) { _, message in
                        Text(message).font(.caption)
                    }
                }
                .background(FormPresenterLocator(presenter: presenter).frame(width: 0, height: 0))
                .padding()
            }
        }
    }
}
private struct FormExampleControls: View {
    @ObservedObject private var log = FormExampleLog.shared
    var body: some View {
        VStack {
            Text("Pending events: \(log.pending)")
            Button("Refresh pending") { Task { log.pending = await GravitySDK.instance.pendingDeliveries() } }
            Button("Flush queue") {
                Task {
                    await GravitySDK.instance.flushQueue()
                    log.pending = await GravitySDK.instance.pendingDeliveries()
                }
            }
            Button("Replace user") {
                GravitySDK.instance.setUser(userId: "replacement", sessionId: "replacement-session")
            }
        }
    }
}
private struct FormsUIKitExamples: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> FormsUIKitController { FormsUIKitController() }
    func updateUIViewController(_ controller: FormsUIKitController, context: Context) {}
}
private final class FormsUIKitController: UIViewController {
    private let presenter = FormPresenter()
    private var started = false
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        presenter.controller = self
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 16
        for method in ["modal", "bottom-sheet", "full-screen"] {
            let button = UIButton(type: .system)
            button.setTitle(method, for: .normal)
            button.addAction(
                UIAction { [weak self] _ in self?.presenter.show(method, flow: "none") }, for: .touchUpInside)
            stack.addArrangedSubview(button)
        }
        let pending = UILabel()
        pending.text = "Pending events: 0"
        stack.addArrangedSubview(pending)
        for title in ["Refresh pending", "Flush queue", "Replace user"] {
            let button = UIButton(type: .system)
            button.setTitle(title, for: .normal)
            button.addAction(
                UIAction { _ in
                    if title == "Replace user" {
                        GravitySDK.instance.setUser(userId: "replacement", sessionId: "replacement-session")
                    } else {
                        Task { @MainActor in
                            if title == "Flush queue" { await GravitySDK.instance.flushQueue() }
                            pending.text = "Pending events: \(await GravitySDK.instance.pendingDeliveries())"
                        }
                    }
                }, for: .touchUpInside)
            stack.addArrangedSubview(button)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        let env = ProcessInfo.processInfo.environment
        if !started, let method = env["GRAVITY_FORM_METHOD"] {
            started = true
            presenter.show(method, flow: env["GRAVITY_FORM_FLOW"] ?? "none")
        }
    }
}
