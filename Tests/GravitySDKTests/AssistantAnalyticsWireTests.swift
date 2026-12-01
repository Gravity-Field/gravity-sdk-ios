import Foundation
import Testing
@testable import GravitySDK

/// Assistant events go to the SDK instance that prepared the chat: its section, API key, proxy
/// and options, even if the SDK has been initialized for another section since then.
extension SDKSingletonTests {
    struct AssistantAnalyticsWireTests {

        @Test func eventOfPreviousInstanceIsSentToThatInstance() async throws {
            let previous = try RecordingServer()
            try await previous.start()
            defer { previous.stop() }
            let current = try RecordingServer()
            try await current.start()
            defer { current.stop() }

            let fixture = TemporarySDKFixture(apiKey: "new-key", section: "new-section")
            fixture.initialize()
            defer { fixture.initialize() }
            GravitySDK.instance.setOptions(options: nil, contentSettings: nil, proxyUrl: current.url)

            let scope = AssistantEventScope(
                destination: EventDestination(section: "old-section", apiKey: "old-key", proxyUrl: previous.url),
                options: Options(isReturnCounter: true),
                pageContext: PageContext(type: .other, data: [], location: "/assistant"),
                customUser: User(custom: "old-user", ses: "old-session"),
                identity: GravityRepository.instance.sessionManager.snapshot(customUser: nil),
                campaignId: "campaign-1",
                threadId: "thread-42"
            )
            AssistantAnalytics.instance.track(.dialogClose, scope: scope)

            let requests = await previous.waitFor(1)
            let event = try #require(requests.first { $0.path.hasSuffix("/event") })
            #expect(event.headers["authorization"] == "Bearer old-key")
            #expect(event.body["sec"] as? String == "old-section")
            let options = try #require(event.body["options"] as? [String: Any])
            #expect(options["isReturnCounter"] as? Bool == true)
            #expect(current.recorded.allSatisfy { !$0.path.hasSuffix("/event") })
            withExtendedLifetime(fixture) {}
        }
    }
}
