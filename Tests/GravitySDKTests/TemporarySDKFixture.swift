import Foundation
@testable import GravitySDK

/// Owns the outbox directory and configuration scope; keep it alive until async requests finish.
/// No test namespace reaches Application Support.
final class TemporarySDKFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let apiKey: String
    let section: String
    private let configurationScope: UUID

    init(apiKey: String = "test", section: String = "test") {
        self.apiKey = apiKey
        self.section = section
        configurationScope = Self.captureConfiguration()
    }

    @discardableResult
    func initialize(callback: GravityEventCallback? = nil, repository: GravityRepository = .instance,
                    proxyUrl: String? = nil, logListener: GravityLogListener? = nil) -> GravitySDK {
        let store = VisibleImpressionStore(fileURL: root.appendingPathComponent("queue.json"))
        let sdk = GravitySDK(apiKey: apiKey, section: section, gravityEventCallback: callback,
            productViewBuilder: nil, productFilter: nil, uiSettings: nil, visibleImpressionStore: store, repository: repository)
        if let proxyUrl { sdk.proxyUrl = proxyUrl }
        sdk.logListener = logListener
        return initialize(sdk)
    }

    /// Custom UI harnesses share the same queue ownership and foreground scope.
    @discardableResult
    func initialize(_ sdk: GravitySDK) -> GravitySDK {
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

    private struct ConfigurationScope {
        let id: UUID
        var previous: SdkConfigurationSnapshot
    }
    private static let configurationLock = NSLock()
    private static var configurationScopes: [ConfigurationScope] = []

    private static func captureConfiguration() -> UUID {
        configurationLock.lock(); defer { configurationLock.unlock() }
        let id = UUID()
        configurationScopes.append(ConfigurationScope(id: id, previous: SdkConfiguration.shared.snapshot))
        return id
    }

    private static func restoreConfiguration(_ id: UUID) {
        configurationLock.lock(); defer { configurationLock.unlock() }
        guard let index = configurationScopes.firstIndex(where: { $0.id == id }) else { return }
        let previous = configurationScopes[index].previous
        if index == configurationScopes.count - 1 {
            SdkConfiguration.shared.update { $0 = previous }
        } else {
            // An expectation or task can release an older fixture after the next one starts.
            // Preserve the active settings and pass its restoration point to the newer scope.
            configurationScopes[index + 1].previous = previous
        }
        configurationScopes.remove(at: index)
    }

    deinit {
        Self.restoreConfiguration(configurationScope)
        if forcesForeground {
            Self.foregroundLock.lock()
            Self.forcingFixtures -= 1
            if Self.forcingFixtures == 0 { GravitySDK.initialForegroundForTests = Self.savedForeground }
            Self.foregroundLock.unlock()
        }
        try? FileManager.default.removeItem(at: root)
    }
}
