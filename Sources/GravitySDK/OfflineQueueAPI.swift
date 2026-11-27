import Foundation

/// Offline delivery of `/event` requests.
///
/// An event is written to a queue in the app's container before it is sent and removed once the
/// server confirms it. Delivery is at-least-once: when an answer is lost on the way back, or the
/// removal from the queue file fails, the same event can reach the server twice.
///
/// The queue works only while the app is running. There is no background task: in the
/// background its timers stop, each `flushQueue()` or wake-up sends one event, and a pause keeps
/// running, so back in the foreground the queue waits only for what is left of it.
///
/// Queued events are sent at most 5 per second. Only a successful online `/visit`, `/choose` or
/// `/event` request wakes the queue early. Such a request, a restored network, the return to the
/// foreground and a settings change end only a pause after a network failure; a pause after a
/// server error or one asked for with `Retry-After` runs to its end. A pause after a configuration
/// error (401, 403, 404, 407, 3xx) ends with a new or removed `proxyUrl`, `initialize` with another
/// API key or section, `flushQueue()`, `clearQueue()` or its own timer; a new or removed
/// `proxyUrl` and another API key or section end a network pause too.
/// `proxyUrl` from `setOptions` is read when an event is sent, not when it is queued, and stays
/// across `initialize`.
///
/// The queue lives in the container of the process that runs the SDK; no App Group is used. An
/// app extension therefore has a queue of its own, separate from the app's, and its events are
/// sent only while the SDK runs in that extension again.
extension GravitySDK {
    /// Whether SDK error reports are sent to sdk-sentry. Defaults to `true`; local logs are
    /// unaffected. May be set before `initialize` and survives repeated initialization.
    /// While disabled, reports are neither buffered nor counted against the report limit.
    public var errorReportingEnabled: Bool {
        get { SdkConfiguration.shared.snapshot.errorReportingEnabled }
        set { SdkConfiguration.shared.update { $0.errorReportingEnabled = newValue } }
    }

    /// Settings of the offline `/event` queue; see `OfflineQueueSettings`. They apply to `/event`
    /// only: a modal visible impression (WRIMP) keeps its own durable store either way. The
    /// settings survive `initialize`. A change makes the queue look again and ends only a pause
    /// after a network failure. With `enabled: false` new events are sent online once, without
    /// the queue; events already queued stay on disk and are sent, if not expired, after the queue is
    /// enabled again.
    public var offlineQueueSettings: OfflineQueueSettings {
        get { OfflineQueueConfiguration.shared.value }
        set {
            OfflineQueueConfiguration.shared.value = newValue
            guard Self.isInitialized else { return }
            let queue = offlineEventQueue
            Task { await queue.settingsChanged() }
        }
    }

    /// Sends the queued events of the current API key and section now and returns when the pass
    /// ends: the queue is empty or a failure paused it again.
    ///
    /// It ends a pause after a network failure, a server error (408, 429, 5xx) or a configuration
    /// error (401, 403, 404, 407, 3xx); a growing pause keeps its step. A pause the server asked
    /// for with `Retry-After` is respected: nothing is sent and the call returns at once. Events
    /// still go out at most 5 per second, so on a full queue of 500 the call takes about 100 s.
    /// In the background it sends one event. With the queue disabled (`enabled: false`) it
    /// returns at once, sends nothing and ends no pause. Replayed responses never present
    /// campaigns. Before `initialize` it does nothing.
    public func flushQueue() async {
        guard Self.isInitialized else { return }
        await offlineEventQueue.flush()
    }

    /// Drops every queued `/event` request for good, whatever API key and section it was
    /// queued under, and cancels their retries. A request already received by the server
    /// cannot be recalled; the answer to one still on the wire is ignored and the event is
    /// not queued again.
    ///
    /// A pause after a network or configuration error ends. A pause after a server error
    /// (408, 429, 5xx) or one the server asked for with `Retry-After` stays, with its
    /// backoff step: queued events are retried only after it ends. A modal visible impression
    /// (WRIMP) waiting for delivery is not touched and keeps its campaign protected until
    /// the server confirms it or 24 hours pass. Throws `OfflineQueueError.storageUnavailable`
    /// when storage refused to remove the events; every queue is still tried. Before `initialize`
    /// it does nothing and does not throw.
    public func clearQueue() async throws {
        guard Self.isInitialized else { return }
        try await EventQueueRegistry.clearAll()
    }

    /// Number of `/event` requests of the current API key and section still awaiting delivery.
    /// Queues of other keys or sections and a modal visible impression (WRIMP) are not counted.
    /// Reads the local queue only; nothing is sent. Before `initialize` it does nothing and
    /// returns 0.
    public func pendingDeliveries() async -> Int {
        guard Self.isInitialized else { return 0 }
        return await offlineEventQueue.pendingCount()
    }
}
