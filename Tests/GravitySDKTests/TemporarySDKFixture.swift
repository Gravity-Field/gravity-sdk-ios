import Foundation
@testable import GravitySDK

/// Owns the entire outbox directory; no test namespace reaches Application Support.
final class TemporarySDKFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let apiKey: String
    let section: String

    init(apiKey: String = "test", section: String = "test") {
        self.apiKey = apiKey
        self.section = section
    }

    @discardableResult
    func initialize(callback: GravityEventCallback? = nil) -> GravitySDK {
        let store = VisibleImpressionStore(fileURL: root.appendingPathComponent("queue.json"))
        let sdk = GravitySDK(apiKey: apiKey, section: section, gravityEventCallback: callback,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil, visibleImpressionStore: store)
        sdk.offlineEventQueue = EventQueueRegistry.makeQueue(fileURL: root.appendingPathComponent("events.json"), apiKey: apiKey)
        if !forcesForeground {
            forcesForeground = true
            Self.foregroundLock.lock()
            if Self.forcingFixtures == 0 { Self.savedForeground = GravitySDK.initialForegroundForTests }
            Self.forcingFixtures += 1
            Self.foregroundLock.unlock()
        }
        GravitySDK.initialForegroundForTests = true
        GravitySDK.initialize(sdk)
        return sdk
    }

    /// The fixture starts its queues in the foreground; the value before the first live fixture
    /// (nil: the real application state) comes back when the last one goes.
    private var forcesForeground = false
    private static let foregroundLock = NSLock()
    private static var forcingFixtures = 0
    private static var savedForeground: Bool?

    deinit {
        if forcesForeground {
            Self.foregroundLock.lock()
            Self.forcingFixtures -= 1
            if Self.forcingFixtures == 0 { GravitySDK.initialForegroundForTests = Self.savedForeground }
            Self.foregroundLock.unlock()
        }
        try? FileManager.default.removeItem(at: root)
    }
}
