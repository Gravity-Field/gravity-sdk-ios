import Foundation

extension GravitySDK {
    /// Applies to optional /event delivery only; modal WRIMP keeps its separate
    /// mandatory durable store. These settings survive SDK initialization. A change
    /// makes the queue look again and ends only a pause after a network failure.
    public var offlineQueueSettings: OfflineQueueSettings {
        get { OfflineQueueConfiguration.shared.value }
        set {
            OfflineQueueConfiguration.shared.value = newValue
            guard Self.isInitialized else { return }
            let queue = offlineEventQueue
            Task { await queue.settingsChanged() }
        }
    }

    /// Attempts queued events now, ending a pause after a network failure, a server
    /// error or a configuration error (401, 403, 404, 407, 3xx); a growing pause keeps
    /// its step. A pause the server asked for with `Retry-After` is respected: nothing
    /// is sent. With the queue disabled nothing is sent and no pause ends. Replayed
    /// responses never present campaigns.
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
