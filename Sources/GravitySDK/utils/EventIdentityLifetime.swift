import Foundation

/// The shared marker is an invalidation journal for unbound entries in every
/// API-key namespace. Its lock also serializes binding writes with identity changes.
internal final class EventIdentityLifetime: @unchecked Sendable {
    struct Snapshot: Sendable { let token: String?; let processToken: UUID }
    let initialProcessToken = UUID()
    private var processToken: UUID?
    private var readToken: (() -> String?)?
    private let lock = NSRecursiveLock()
    private let fileURL: URL?
    private let write: (Data, URL) throws -> Void
    private let log: (String) -> Void
    private var token: String?

    init(fileURL: URL, write: @escaping (Data, URL) throws -> Void = EventIdentityLifetime.writeMarker,
         log: @escaping (String) -> Void = { _ in }) {
        self.fileURL = fileURL
        self.write = write
        self.log = log
        if let data = try? Data(contentsOf: fileURL), let value = try? JSONDecoder().decode(UUID.self, from: data) {
            token = value.uuidString
        } else {
            let value = UUID()
            do { try write(JSONEncoder().encode(value), fileURL); token = value.uuidString }
            catch { token = nil; log("Anonymous event binding disabled because the lifetime marker is unavailable") }
        }
    }

    /// Production tokens share the UID preference transaction; custom identities
    /// never write this storage. Missing tokens represent the initial lifetime.
    convenience init(storage: Prefs) {
        self.init(fileURL: nil, readToken: { storage.eventIdentityToken })
    }

    private init(fileURL: URL?, readToken: @escaping () -> String?) {
        self.fileURL = fileURL
        self.readToken = readToken
        self.write = EventIdentityLifetime.writeMarker
        self.log = { message in GravityLogger.e("EventQueue", message, sendToBack: false) }
        self.token = nil
    }

    func scoped<T>(_ operation: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }; return try operation()
    }

    func snapshot() -> Snapshot {
        scoped { Snapshot(token: readToken?() ?? token, processToken: processToken ?? initialProcessToken) }
    }

    func matches(_ snapshot: String?, process: UUID? = nil) -> Bool {
        scoped {
            snapshot != nil && snapshot == (readToken?() ?? token)
                && (process == nil || process == (processToken ?? initialProcessToken))
        }
    }

    /// An unavailable current token is a process-only barrier, not evidence of
    /// a durable identity change. After restart the persisted token decides.
    func hasDurablyEnded(_ snapshot: String?) -> Bool {
        scoped {
            guard let snapshot else { return true }
            guard let current = readToken?() ?? token else { return false }
            return snapshot != current
        }
    }

    /// Invalidate deferred bindings in memory without filesystem or preferences access.
    func endInMemory() { scoped { processToken = UUID() } }

    /// In production the operation persists UID and token in one preferences
    /// synchronization. Queue storage can never add an identity API failure.
    func end(_ identityChange: () throws -> Void = {}) rethrows {
        endInMemory()
        try identityChange()
        guard readToken == nil, let fileURL else { return }
        let value = UUID()
        do {
            try write(JSONEncoder().encode(value), fileURL)
            scoped { token = value.uuidString }
        } catch {
            log("Lifetime marker write failed; unbound events remain anonymous in this process")
        }
    }

    private static func writeMarker(_ data: Data, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var resource = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? resource.setResourceValues(values)
    }
}
