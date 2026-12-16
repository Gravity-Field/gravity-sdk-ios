import Foundation
import GravitySDK
import SwiftUI
import UIKit

@main
struct GravitySDKDemoApp: App {

    private static var demoConfiguration: (apiKey: String, section: String)? {
        let environment = ProcessInfo.processInfo.environment
        if let mock = environment["GRAVITY_TOOLTIP_MOCK_URL"], let url = URL(string: mock),
           ["127.0.0.1", "localhost"].contains(url.host ?? "") {
            return ("fixture-key", "tooltip-" + (environment["GRAVITY_TOOLTIP_RUN"] ?? "manual"))
        }
        if let mock = environment["GRAVITY_FORM_MOCK_URL"], let url = URL(string: mock),
           ["127.0.0.1", "localhost"].contains(url.host ?? "") {
            return ("fixture-key", "forms-" + (environment["GRAVITY_FORM_RUN"] ?? "manual"))
        }
        guard let apiKey = environment["GRAVITY_DEMO_API_KEY"], !apiKey.isEmpty,
              let section = environment["GRAVITY_DEMO_SECTION"], !section.isEmpty else {
            return nil
        }
        return (apiKey, section)
    }

    init() {
        #if DEBUG
        GravitySDK.instance.errorReportingEnabled = false
        #endif
        guard let configuration = Self.demoConfiguration else {
            if !GravitySDK.isInitialized {
                GravitySDK.initialize(apiKey: "offline-fixture", section: "tooltip-local-\(UUID().uuidString)",
                    gravityEventCallback: TooltipExampleLog.shared.record, logLevel: .debug)
                GravitySDK.instance.setUser(userId: "offline-tooltip-demo", sessionId: "offline-tooltip-session")
            }
            return
        }
        if let mock = ProcessInfo.processInfo.environment["GRAVITY_TOOLTIP_MOCK_URL"],
           let url = URL(string: mock), ["127.0.0.1", "localhost"].contains(url.host ?? "") {
            if ProcessInfo.processInfo.environment["GRAVITY_TOOLTIP_LATE_INITIALIZATION"] == "1" { return }
            GravitySDK.initialize(apiKey: configuration.apiKey, section: configuration.section,
                gravityEventCallback: TooltipExampleLog.shared.record, logLevel: .debug)
            TooltipDemoRouting.setProxy(mock)
            return
        }
        if let mock = ProcessInfo.processInfo.environment["GRAVITY_FORM_MOCK_URL"],
           let url = URL(string: mock), ["127.0.0.1", "localhost"].contains(url.host ?? "") {
            GravitySDK.initialize(apiKey: configuration.apiKey, section: configuration.section,
                gravityEventCallback: FormExampleLog.shared.record,
                inAppPreparation: InAppPreparation { content, _ in
                    if ProcessInfo.processInfo.environment["GRAVITY_FORM_FLOW"] == "failed", content.step == 2 {
                        _ = try? await URLSession.shared.data(from: URL(string: mock + "/prepare")!)
                        return nil
                    }
                    return content
                })
            TooltipDemoRouting.setProxy(mock)
            return
        }
        GravitySDK.initialize(
            apiKey: configuration.apiKey,
            section: configuration.section,
            gravityEventCallback: TooltipExampleLog.shared.record,
            productViewBuilder: ReviewPromptCoordinator.shared.integration.productViewBuilder,
            logLevel: LogLevel.debug,
            inAppPreparation: ReviewPromptCoordinator.shared.integration.preparation()
        )
        GravitySDK.instance.setLogListener { logLevel, message in
            print("GravitySDK \(logLevel): \(message)")
        }
    }

    var body: some Scene {
        WindowGroup {
            if Self.demoConfiguration != nil {
                if ProcessInfo.processInfo.environment["GRAVITY_TOOLTIP_MOCK_URL"] != nil { TooltipExampleView() }
                else if ProcessInfo.processInfo.environment["GRAVITY_FORM_MOCK_URL"] != nil { FormsExampleView() }
                else { ContentView() }
            } else {
                NavigationStack {
                    VStack(spacing: 20) {
                        Text("Set GRAVITY_DEMO_API_KEY and GRAVITY_DEMO_SECTION for real campaigns. Offline tooltip cases need no key.")
                        NavigationLink("Tooltip & anchors") { TooltipAnchorsDemoView() }
                    }.padding()
                }
            }
        }
    }
}

struct DemoProductViewBuilder: LegacyProductViewBuilder {
    func createView(
        slot: Slot,
        content: CampaignContent,
        campaign: Campaign
    ) -> UIView {
        ProductView(slot: slot)
    }
}
