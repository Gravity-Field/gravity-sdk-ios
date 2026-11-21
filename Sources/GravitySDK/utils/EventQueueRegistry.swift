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

    /// The directory of the namespace files; call with `lock` held.
    private static var root: URL {
        rootOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GravitySDK/events", isDirectory: true)
    }

    static func queue(apiKey: String, section: String) -> OfflineEventQueue {
        let key = SHA256.hash(data: Data((apiKey + "\n" + section).utf8)).map { String(format: "%02x", $0) }.joined()
        lock.lock()
        defer { lock.unlock() }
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

    /// `clearQueue` (row 13): every queue open in this process is cleared, whatever its API key
    /// and section, a queue opened while this runs included; then the namespace files
    /// (`^[0-9a-f]{64}\.json$`) of namespaces not open here are deleted, in each open queue's
    /// directory and in the namespace root. An open queue's file stays: the queue has emptied it
    /// and may be writing it. Everything is tried; the first failure (a queue that could not be
    /// cleared, a directory that could not be listed, a file that could not be removed) is thrown
    /// at the end as `OfflineQueueError.storageUnavailable`.
    static func clearAll() async throws {
        var failed = false
        var cleared: Set<ObjectIdentifier> = []
        var plan = deletionPlan(excluding: cleared)
        // A queue opened after a snapshot is cleared too, before any file is deleted.
        while !plan.uncleared.isEmpty {
            for queue in plan.uncleared {
                cleared.insert(ObjectIdentifier(queue))
                do { try await queue.clear() } catch { failed = true }
            }
            plan = deletionPlan(excluding: cleared)
        }
        if !deleteNamespaceFiles(in: plan.directories, keeping: plan.kept) { failed = true }
        guard !failed else {
            Task { @MainActor in GravityLogger.e("EventQueue", "Event queue clear could not remove every queue", sendToBack: false) }
            throw OfflineQueueError.storageUnavailable
        }
    }

    /// A snapshot for `clearAll`: open queues not in `cleared`, the files of every open queue
    /// (resolved paths) and the directories to scan (the root and each open queue's directory).
    private static func deletionPlan(excluding cleared: Set<ObjectIdentifier>)
        -> (uncleared: [OfflineEventQueue], kept: Set<String>, directories: [URL]) {
        lock.lock()
        defer { lock.unlock() }
        made.removeAll { $0.value == nil }
        let open = made.compactMap(\.value)
        var seen: Set<String> = []
        let directories = ([root] + open.map { $0.fileURL.deletingLastPathComponent() })
            .filter { seen.insert($0.resolvingSymlinksInPath().path).inserted }
        return (open.filter { !cleared.contains(ObjectIdentifier($0)) },
                Set(open.map { $0.fileURL.resolvingSymlinksInPath().path }), directories)
    }

    /// Deletes the namespace files in `directories` not in `kept`; false if a directory exists but
    /// cannot be listed or a file could not be removed. A missing directory holds no events.
    private static func deleteNamespaceFiles(in directories: [URL], keeping kept: Set<String>) -> Bool {
        let manager = FileManager.default
        var succeeded = true
        for directory in directories {
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: directory.path, isDirectory: &isDirectory) else { continue }
            guard isDirectory.boolValue, let urls = try? manager.contentsOfDirectory(at: directory,
                    includingPropertiesForKeys: [.isRegularFileKey]) else { succeeded = false; continue }
            for url in urls where OfflineEventQueue.isNamespaceFile(url.lastPathComponent)
                && !kept.contains(url.resolvingSymlinksInPath().path) {
                guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
                do { try manager.removeItem(at: url) }
                catch { if manager.fileExists(atPath: url.path) { succeeded = false } }
            }
        }
        return succeeded
    }

    /// The identity lifetime the queues of the namespace root share, made if none is alive. The
    /// SDK before `initialize` ends it on identity changes without opening a queue.
    static func sharedIdentityLifetime() -> EventIdentityLifetime {
        lock.lock()
        defer { lock.unlock() }
        return identityLifetime(in: root)
    }

    /// The lifetime shared by the queues in `directory`, made if none is alive.
    private static func identityLifetime(in directory: URL) -> EventIdentityLifetime {
        let marker = directory.appendingPathComponent("identity-lifetime.json")
        lock.lock()
        defer { lock.unlock() }
        if let existing = lifetimes[marker.path]?.value { return existing }
        let lifetime = EventIdentityLifetime(storage: Prefs.shared)
        let weak = WeakEventLifetime()
        weak.value = lifetime
        lifetimes[marker.path] = weak
        return lifetime
    }

    /// Warning: `clearQueue` scans the directory of every queue made here and deletes each
    /// `<64 hex>.json` file in it that no open queue owns. Put a queue only in a directory that
    /// holds nothing else of that name.
    static func makeQueue(fileURL: URL, apiKey: String,
                          report: @escaping @Sendable (QueueReport) -> Void = { _ = GravityRepository.instance.reportEventQueue($0) }) -> OfflineEventQueue {
        let holder = WeakEventQueue()
        let lifetime = identityLifetime(in: fileURL.deletingLastPathComponent())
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
