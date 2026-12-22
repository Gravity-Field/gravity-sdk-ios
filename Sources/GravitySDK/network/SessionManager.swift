import Foundation

/// Errors from an explicit identity change. A storage error means that the
/// session was cleared, but the device may still contain its previous UID.
public enum GravityUserIdError: Error, Equatable {
    case invalidUserId
    case storageWriteFailed
    case storageRemovalFailed
}

internal protocol UserIdStorage {
    func getUserId() -> String?
    var needsIdentityPersistence: Bool { get }
    func setUserId(_ uid: String) throws
    /// Removes any stored value, including malformed values hidden by getUserId.
    /// An already absent key is a no-op.
    func removeUserId() throws
    func resetUserId() throws
    func restoreUserId(_ uid: String) throws
}

internal extension UserIdStorage {
    var needsIdentityPersistence: Bool { false }
    func resetUserId() throws { try removeUserId() }
    func restoreUserId(_ uid: String) throws { try setUserId(uid) }
}

/// One session initializer per anonymous identity. Network work happens
/// outside the lock; identity changes and synchronous storage mutations are atomic.
internal final class SessionManager {
    static let contentIdentityDidChange = Notification.Name("ai.gravityfield.GravitySDK.contentIdentityDidChange")
    struct Request {
        /// The content/custom-user generation: stale results cannot be shown.
        let generation: UInt64
        let user: User
        fileprivate let identityGeneration: UInt64
        fileprivate let instanceGeneration: UInt64
        fileprivate let initializer: UUID?
        fileprivate var allowsAdoption = true
    }

    /// The identity known when a visit/event was raised, before its Task starts.
    struct Snapshot {
        let generation: UInt64
        fileprivate let identityGeneration: UInt64
        fileprivate let instanceGeneration: UInt64
        let user: User
    }

    private let lock = NSLock()
    private let storage: UserIdStorage
    private var version: UInt64 = 0
    private var contentOwner: UInt64 = 0
    /// The custom user before a repeated `initialize`, until the host names a user or anonymous
    /// inline content loads. The same user keeps the loaded inline content.
    private var pendingContentUser: String?
    // Only reset/restore replace the device's anonymous identity.
    private var identityVersion: UInt64 = 0
    private var instanceVersion: UInt64 = 0
    private var uid: String?
    private var session: String?
    private var uidOnDisk = false
    private var initializer: UUID?
    private var contentInitializer: UUID?
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var released: [CheckedContinuation<Void, Never>] = []
    private var listener: ((String?) -> Void)?
    private var notifiedUid: String?

    init(storage: UserIdStorage) {
        self.storage = storage
        uid = storage.getUserId()
        uidOnDisk = uid != nil
    }

    private func scoped<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer {
            let resumed = released
            released.removeAll()
            lock.unlock()
            // Resuming a task waits for its running cancellation handler, which takes this lock.
            resumed.forEach { $0.resume() }
        }
        return try body()
    }

    var generation: UInt64 { scoped { version } }
    var contentIdentity: UInt64 { scoped { contentOwner } }
    func isIdentityCurrent(_ value: UInt64) -> Bool { scoped { contentOwner == value } }
    func contentSnapshot() -> (generation: UInt64, owner: UInt64) {
        scoped {
            if pendingContentUser != nil { changeContentOwnerLocked() }
            return (version, contentOwner)
        }
    }
    var parkedRequestCount: Int { scoped { waiters.count } }
    func isCurrent(_ generation: UInt64) -> Bool { scoped { version == generation } }
    /// The answer of the content request in flight is the one that names this device.
    var isOpeningDevice: Bool { scoped { uid == nil && initializer != nil && initializer == contentInitializer } }

    func setListener(_ listener: ((String?) -> Void)?) { scoped { self.listener = listener } }

    private func note(_ value: String?) {
        guard notifiedUid != value else { return }
        notifiedUid = value
        if let listener { DispatchQueue.main.async { listener(value) } }
    }

    private func releaseWaiters() {
        released.append(contentsOf: waiters.values)
        waiters.removeAll()
    }

    /// Custom-user changes invalidate content but keep an anonymous initializer:
    /// its UID still belongs to this device until reset/restore changes identity.
    func invalidate() { scoped { invalidateContentLocked() } }

    /// Invalidates requests for a new custom user or session; `previous` is nil for the anonymous user.
    func invalidate(previous: String?, next: String) {
        scoped {
            let owner = pendingContentUser ?? previous
            invalidateContentLocked(identityChanged: owner != next)
            pendingContentUser = nil
        }
    }

    func invalidateInstance(identityChanged: Bool = false, previousUser: String? = nil) {
        scoped {
            instanceVersion &+= 1
            if let previousUser { pendingContentUser = previousUser }
            // A dispatched anonymous initializer still belongs to this device.
            invalidateContentLocked(identityChanged: identityChanged)
        }
    }

    /// A content lease captured before setUser may still send independently,
    /// but only a POST dispatched before that change may adopt its device UID.
    func dispatched(_ request: Request) -> Request {
        scoped {
            var sent = request
            sent.allowsAdoption = request.generation == version
            return sent
        }
    }

    private func invalidateContentLocked(identityChanged: Bool = true) {
        version &+= 1
        releaseWaiters()
        if identityChanged { changeContentOwnerLocked() }
    }

    private func changeContentOwnerLocked() {
        pendingContentUser = nil
        contentOwner &+= 1
        // Observers may read the generation, so notify after releasing the session lock.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NotificationCenter.default.post(name: Self.contentIdentityDidChange, object: self)
        }
    }

    private func invalidateLocked() {
        identityVersion &+= 1
        initializer = nil
        invalidateContentLocked()
    }

    func snapshot(customUser: User?, generation: UInt64? = nil) -> Snapshot {
        scoped {
            Snapshot(generation: generation ?? version, identityGeneration: identityVersion, instanceGeneration: instanceVersion,
                     user: customUser ?? User(uid: uid, ses: session))
        }
    }

    func resetUser() throws {
        try scoped {
            let previous = uid
            invalidateLocked()
            uid = nil
            session = nil
            uidOnDisk = false
            defer {
                if notifiedUid == nil { notifiedUid = previous }
                note(nil)
            }
            // A failed disk removal is reported, but cannot resurrect memory identity.
            try storage.resetUserId()
        }
    }

    func restoreUserId(_ value: String) throws {
        let restored = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !restored.isEmpty else {
            throw GravityUserIdError.invalidUserId
        }
        try scoped {
            let previous = uid
            let previousOnDisk = uidOnDisk
            invalidateLocked()
            session = nil
            do { try storage.restoreUserId(restored) }
            catch {
                uid = previous
                uidOnDisk = previousOnDisk
                throw error
            }
            uid = restored
            uidOnDisk = true
            note(restored)
        }
    }

    /// Reading storage is not a change notification and does not create a session.
    func cachedUser(customUser: User?) -> User {
        scoped { customUser ?? User(uid: uid, ses: session) }
    }

    /// Returns nil when the calling task is cancelled, even if a UID is cached.
    func getUserId() async -> String? {
        while true {
            if Task.isCancelled { return nil }
            let result: (Bool, String?) = scoped {
                (initializer == nil, uid)
            }
            if result.0 { return result.1 }
            await waitForInitializer()
        }
    }

    private func waitForInitializer(generation: UInt64? = nil, identityGeneration: UInt64? = nil) async {
        let id = UUID()
        await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                scoped {
                    if Task.isCancelled || initializer == nil || generation.map({ $0 != version }) == true
                        || identityGeneration.map({ $0 != identityVersion }) == true { released.append(continuation) }
                    else { waiters[id] = continuation }
                }
            }
        }, onCancel: {
            self.scoped { self.waiters.removeValue(forKey: id).map { self.released.append($0) } }
        })
    }

    func beginRequest(customUser: User?, generation: UInt64, raisedIdentity: Snapshot? = nil, preserveSnapshot: Bool = false) async throws -> Request {
        while true {
            try Task.checkCancellation()
            var parkedStale = false
            let result: Request? = try scoped {
                // Content requests may stop before sending. Analytics must be sent
                // even if their content generation is no longer current.
                guard raisedIdentity != nil || generation == version else { throw CancellationError() }
                // An old instance's content request is rejected by its batch configuration; it
                // never waits for the replacement's session. Analytics keep the session gate.
                if preserveSnapshot, let raised = raisedIdentity, raised.instanceGeneration != instanceVersion {
                    return Request(generation: raised.generation, user: customUser ?? raised.user,
                                   identityGeneration: raised.identityGeneration, instanceGeneration: raised.instanceGeneration, initializer: nil)
                }
                if preserveSnapshot, let raised = raisedIdentity, raised.generation != version {
                    // Like Flutter: a content request that went stale before sending keeps its own
                    // custom user; a session-user request waits for a session being opened and goes
                    // with the current session, or with its captured user when there is none (after
                    // resetUser). The POST is not current, so it never adopts (`dispatched`).
                    if customUser == nil, initializer != nil { parkedStale = true; return nil }
                    let user = customUser ?? (session != nil ? User(uid: uid, ses: session) : raised.user)
                    return Request(generation: raised.generation, user: user,
                                   identityGeneration: raised.identityGeneration, instanceGeneration: raised.instanceGeneration, initializer: nil)
                }
                if let customUser {
                    return Request(generation: generation, user: customUser,
                                   identityGeneration: raisedIdentity?.identityGeneration ?? identityVersion,
                                   instanceGeneration: raisedIdentity?.instanceGeneration ?? instanceVersion,
                                   initializer: nil)
                }
                if let raised = raisedIdentity, raised.identityGeneration != identityVersion,
                   raised.user.uid != nil {
                    // A known old user never takes the new user's session gate.
                    // Adopt a session only when it belongs to the same UID.
                    let known = raised.user
                    let ses = known.ses ?? (known.uid == uid ? session : nil)
                    let owner = User(uid: known.uid, custom: known.custom, ses: ses, attributes: known.attributes)
                    return Request(generation: generation, user: owner,
                                   identityGeneration: raised.identityGeneration, instanceGeneration: raised.instanceGeneration, initializer: nil)
                }
                guard initializer == nil else { return nil }
                let owner = session == nil ? UUID() : nil
                initializer = owner
                if preserveSnapshot { contentInitializer = owner }
                return Request(generation: generation, user: User(uid: uid, ses: session),
                               identityGeneration: identityVersion, instanceGeneration: raisedIdentity?.instanceGeneration ?? instanceVersion, initializer: owner)
            }
            if let result { return result }
            // A stale content request only waits for the session being opened (see above).
            await waitForInitializer(generation: raisedIdentity == nil ? generation : nil,
                identityGeneration: parkedStale || raisedIdentity?.user.uid == nil ? nil : raisedIdentity?.identityGeneration)
        }
    }

    func accept(_ user: User?, for request: Request) throws {
        try scoped {
            guard request.identityGeneration == identityVersion,
                  request.user.custom == nil, request.allowsAdoption else { return }
            session = user?.ses ?? session
            if let value = user?.uid, !value.isEmpty {
                let changed = uid != value
                let needsWrite = changed || !uidOnDisk || storage.needsIdentityPersistence
                uid = value
                if needsWrite {
                    uidOnDisk = false
                    // The request already succeeded. Keep the actual server UID
                    // in memory even on storage failure, and retry on its next echo.
                    defer { note(value) }
                    try storage.setUserId(value)
                    uidOnDisk = true
                } else { note(value) }
            }
        }
    }

    func finish(_ request: Request) {
        scoped {
            guard request.identityGeneration == identityVersion, let owner = request.initializer,
                  initializer == owner else { return }
            initializer = nil
            releaseWaiters()
        }
    }
}
