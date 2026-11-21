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

    /// Drops every queued /event request for good, whatever API key and section it was
    /// queued under, and cancels their retries. A request already received by the server
    /// cannot be recalled; the answer to one still on the wire is ignored and the event is
    /// not queued again.
    ///
    /// A pause after a network or configuration error ends. A pause after a server error
    /// (408, 429, 5xx) or one the server asked for with `Retry-After` stays, with its
    /// backoff step: queued events are retried only after it ends. A modal visible impression
    /// (WRIMP) waiting for delivery is not touched and keeps its campaign protected until
    /// the server confirms it or 24 hours pass. Throws `OfflineQueueError.storageUnavailable`
    /// when storage refused to remove the events; every queue is still tried.
    public func clearQueue() async throws {
        guard Self.isInitialized else { return }
        try await EventQueueRegistry.clearAll()
    }

    /// Number of /event requests of the current API key and section still awaiting
    /// delivery, excluding modal WRIMP.
    public func pendingDeliveries() async -> Int {
        guard Self.isInitialized else { return 0 }
        return await offlineEventQueue.pendingCount()
    }
}
