import Foundation
import CryptoKit

private final class WeakEventLifetime { weak var value: EventIdentityLifetime? }

private final class WeakEventQueue: @unchecked Sendable {
    weak var value: OfflineEventQueue?
}

internal enum EventQueueRegistry {
    private static let lock = NSRecursiveLock()
    private static var lifetimes: [String: WeakEventLifetime] = [:]
    private static var queues: [String: WeakEventQueue] = [:]
    /// Every queue `makeQueue` created that is still alive.
    private static var made: [WeakEventQueue] = []
    /// Tests: the directory of the namespace files instead of `Application Support/GravitySDK/events`.
    static var rootOverrideForTests: URL? {
        get { lock.lock(); defer { lock.unlock() }; return rootOverride }
        set { lock.lock(); defer { lock.unlock() }; rootOverride = newValue }
    }
    private static var rootOverride: URL?

    static func queue(apiKey: String, section: String) -> OfflineEventQueue {
        let key = SHA256.hash(data: Data((apiKey + "\n" + section).utf8)).map { String(format: "%02x", $0) }.joined()
        lock.lock()
        defer { lock.unlock() }
        let root = rootOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GravitySDK/events", isDirectory: true)
        let fileURL = root.appendingPathComponent(key + ".json")
        // Keyed by file: one queue per namespace file, in Application Support or a test root.
        if let queue = queues[fileURL.path]?.value { return queue }
        let queue = makeQueue(fileURL: fileURL, apiKey: apiKey)
        let weak = WeakEventQueue()
        weak.value = queue
        queues[fileURL.path] = weak
        return queue
    }

    /// The files of the queues open in this process: another namespace's TTL sweep keeps them.
    static func liveFileURLs() -> Set<URL> {
        lock.lock()
        defer { lock.unlock() }
        made.removeAll { $0.value == nil }
        return Set(made.compactMap { $0.value?.fileURL.standardizedFileURL })
    }

    static func makeQueue(fileURL: URL, apiKey: String,
                          report: @escaping @Sendable (QueueReport) -> Void = { _ = GravityRepository.instance.reportEventQueue($0) }) -> OfflineEventQueue {
        let holder = WeakEventQueue()
        let marker = fileURL.deletingLastPathComponent().appendingPathComponent("identity-lifetime.json")
        lock.lock()
        let lifetime: EventIdentityLifetime
        if let existing = lifetimes[marker.path]?.value { lifetime = existing }
        else {
            lifetime = EventIdentityLifetime(storage: Prefs.shared)
            let weak = WeakEventLifetime()
            weak.value = lifetime
            lifetimes[marker.path] = weak
        }
        lock.unlock()
        let queue = OfflineEventQueue(fileURL: fileURL,
            settings: { OfflineQueueConfiguration.shared.value }, log: { message in
                Task { @MainActor in GravityLogger.e("EventQueue", message, sendToBack: false) }
            }, report: report, identityLifetime: lifetime, send: { entry in
                guard let queue = holder.value else { throw CancellationError() }
                return try await GravityRepository.instance.sendDeferredEvent(entry, apiKey: apiKey, queue: queue)
            })
        holder.value = queue
        let tracked = WeakEventQueue()
        tracked.value = queue
        lock.lock()
        made.removeAll { $0.value == nil }
        made.append(tracked)
        lock.unlock()
        return queue
    }
}
