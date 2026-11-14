import Foundation

extension GravitySDK {
    /// Applies to optional /event delivery only; modal WRIMP keeps its separate
    /// mandatory durable store. These settings survive SDK initialization.
    public var offlineQueueSettings: OfflineQueueSettings {
        get { OfflineQueueConfiguration.shared.value }
        set {
            OfflineQueueConfiguration.shared.value = newValue
            guard Self.isInitialized else { return }
            let queue = offlineEventQueue
            Task { await queue.settingsChanged() }
        }
    }

    /// Attempts queued events now. Replayed responses never present campaigns.
    public func flushQueue() async {
        guard Self.isInitialized else { return }
        await offlineEventQueue.flush()
    }

    /// Drops queued /event requests and cancels their active retries. A request
    /// already received by the server cannot be recalled. Disk failure throws.
    public func clearQueue() async throws {
        guard Self.isInitialized else { return }
        try await offlineEventQueue.clear()
    }

    /// Number of /event requests still awaiting delivery, excluding modal WRIMP.
    public func pendingDeliveries() async -> Int {
        guard Self.isInitialized else { return 0 }
        return await offlineEventQueue.pendingCount()
    }
}
