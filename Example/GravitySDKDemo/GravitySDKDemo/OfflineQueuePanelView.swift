import GravitySDK
import SwiftUI

/// Manual QA of offline `/event` delivery: how many events wait in the queue of the current key
/// and section, an explicit flush and clear, the `enabled` setting and a simulated outage.
/// "Simulate offline" routes only Gravity API requests (`/visit`, `/choose`, `/event`) to an
/// unreachable proxy; the device stays online and other traffic is not affected.
/// Polling reads the local queue only; nothing is sent until a button or switch is used.
struct OfflineQueuePanelView: View {
    /// Port 9 (discard) on loopback refuses the connection at once, which the queue treats as a
    /// network failure. HTTPS keeps App Transport Security out of the way: a plain `http://` IP
    /// address could be refused by ATS instead, which counts as a local failure, not an outage.
    private static let offlineProxyUrl = "https://127.0.0.1:9/v2"

    @Environment(\.scenePhase) private var scenePhase
    @State private var pending = 0
    @State private var enabled = GravitySDK.instance.offlineQueueSettings.enabled
    // The SDK does not expose its proxy URL, so the demo remembers what it set for the process.
    @MainActor private static var simulatingOffline = false
    @State private var offline = OfflineQueuePanelView.simulatingOffline
    @State private var status = ""
    // Results of an older operation must not overwrite the status of a newer one.
    @State private var operation = 0

    var body: some View {
        Form {
            Section("Offline queue") {
                Text("\(pending) pending")
                    .font(.headline)
                Toggle("Queue enabled", isOn: Binding(get: { enabled }, set: setEnabled))
                Toggle("Simulate offline", isOn: Binding(get: { offline }, set: setOffline))
            }
            Section {
                Button("Refresh") { run("Refresh") {} }
                Button("Trigger 3 events") { run("Trigger 3 events") { triggerEvents() } }
                Button("Flush") { run("flushQueue()") { await GravitySDK.instance.flushQueue() } }
                Button("Clear", role: .destructive) {
                    run("clearQueue()") { try await GravitySDK.instance.clearQueue() }
                }
            }
            if !status.isEmpty {
                Section("Last action") {
                    Text(status).font(.caption)
                }
            }
        }
        .navigationTitle("Offline queue")
        // Polls only while the screen is shown and the app is active: SwiftUI cancels the task
        // when the view disappears or the scene phase changes.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    // GravitySDK.instance is read in every handler: a later initialize replaces the instance.

    @MainActor private func refresh() async {
        pending = await GravitySDK.instance.pendingDeliveries()
    }

    @MainActor private func run(_ label: String, _ action: @escaping @MainActor () async throws -> Void) {
        operation += 1
        let op = operation
        status = "\(label)…"
        Task { @MainActor in
            let startedAt = Date()
            var failure: Error?
            do { try await action() } catch { failure = error }
            await refresh()
            guard op == operation else { return }
            let took = Int(Date().timeIntervalSince(startedAt) * 1000)
            status = failure.map { "\(label) failed: \($0)" } ?? "\(label) done in \(took) ms, pending \(pending)"
        }
    }

    @MainActor private func triggerEvents() {
        for _ in 0..<3 {
            GravitySDK.instance.triggerEvent(
                events: [CustomEvent(type: "queue-demo", name: "queue-demo")],
                pageContext: PageContext(type: .other, data: [], location: "offline-queue")
            )
        }
    }

    @MainActor private func setEnabled(_ value: Bool) {
        let sdk = GravitySDK.instance
        let current = sdk.offlineQueueSettings
        do {
            // The limits stay as they are; only `enabled` changes.
            sdk.offlineQueueSettings = try OfflineQueueSettings(
                enabled: value, maxEntries: current.maxEntries, maxAge: current.maxAge
            )
            enabled = value
        } catch {
            status = "Settings rejected: \(error)"
        }
    }

    @MainActor private func setOffline(_ value: Bool) {
        // The demo sets no options, content settings or proxy of its own, so nil restores them;
        // a nil proxyUrl removes the proxy and requests go to the Gravity API again.
        GravitySDK.instance.setOptions(
            options: nil, contentSettings: nil, proxyUrl: value ? Self.offlineProxyUrl : nil
        )
        Self.simulatingOffline = value
        offline = value
    }
}
