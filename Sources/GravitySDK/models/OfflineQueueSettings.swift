import Foundation

public struct OfflineQueueSettings: Equatable, Sendable {
    public let enabled: Bool
    public let maxEntries: Int
    public let maxAge: TimeInterval

    public init(enabled: Bool = true, maxEntries: Int = 500, maxAge: TimeInterval = 7 * 24 * 60 * 60) {
        self.enabled = enabled
        self.maxEntries = max(1, maxEntries)
        self.maxAge = maxAge.isFinite ? max(0, maxAge) : 7 * 24 * 60 * 60
    }
}

public enum OfflineQueueError: Error {
    case storageUnavailable
}

internal final class OfflineQueueConfiguration: @unchecked Sendable {
    static let shared = OfflineQueueConfiguration()
    private let lock = NSLock()
    private var stored = OfflineQueueSettings()
    var value: OfflineQueueSettings {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}
