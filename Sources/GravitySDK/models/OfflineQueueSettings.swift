import Foundation

/// Settings of the offline `/event` queue (`GravitySDK.offlineQueueSettings`).
///
/// `enabled` turns the queue on or off; `maxEntries` is the number of events kept per API key
/// and section (the oldest is dropped first); `maxAge` is how long, in seconds, an event may wait
/// before it is dropped. Delivery is at-least-once and happens only while the app is running; see
/// `GravitySDK.flushQueue()`.
public struct OfflineQueueSettings: Equatable, Sendable {
    public let enabled: Bool
    public let maxEntries: Int
    public let maxAge: TimeInterval

    /// The defaults: enabled, 500 entries, 7 days.
    public init() {
        self.enabled = true
        self.maxEntries = 500
        self.maxAge = 7 * 24 * 60 * 60
    }

    /// Throws `OfflineQueueError.invalidSettings` in any build when `maxEntries` is not positive
    /// or `maxAge` (seconds) is not a positive finite number (zero, negative, infinity or NaN).
    /// Values are never clamped. To send events online only, without the queue, use
    /// `enabled: false`.
    public init(enabled: Bool = true, maxEntries: Int = 500, maxAge: TimeInterval = 7 * 24 * 60 * 60) throws {
        if let failure = Self.validationFailure(maxEntries: maxEntries, maxAge: maxAge) {
            throw OfflineQueueError.invalidSettings(failure)
        }
        self.enabled = enabled
        self.maxEntries = maxEntries
        self.maxAge = maxAge
    }

    /// Why these values are invalid, or nil when they are valid.
    static func validationFailure(maxEntries: Int, maxAge: TimeInterval) -> String? {
        if maxEntries <= 0 { return "maxEntries must be positive" }
        if !maxAge.isFinite || maxAge <= 0 { return "maxAge must be a positive finite number" }
        return nil
    }
}

public enum OfflineQueueError: Error, Equatable {
    /// The queue storage could not be written (`clearQueue`).
    case storageUnavailable
    /// `OfflineQueueSettings` got an invalid value; the message names it.
    case invalidSettings(String)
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
