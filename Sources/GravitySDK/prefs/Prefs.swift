import Foundation

internal class Prefs: UserIdStorage {

    static let shared = Prefs()

    internal init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        cachedEventToken = userDefaults.object(forKey: "gravity_event_identity_lifetime") as? String ?? "initial"
    }

    private let keyUserId = "gravity_user_id"
    private let keyEventIdentity = "gravity_event_identity_lifetime"
    private let keyDeviceId = "gravity_device_id"

    private let identityLock = NSRecursiveLock()
    private var lifetimeUnavailable = false
    private let tokenLock = NSLock()
    private var cachedEventToken: String?
    private let userDefaults: UserDefaults

    func setUserId(_ uid: String) throws {
        identityLock.lock(); defer { identityLock.unlock() }
        if lifetimeUnavailable { try changeIdentity(uid: uid); return }
        let previous = getUserId()
        if previous == uid { return }
        userDefaults.set(uid, forKey: keyUserId)
        // Identity APIs promise an observable storage result. Synchronize only
        // UID mutations, then verify readback; this is still a best-effort signal.
        guard userDefaults.synchronize(), getUserId() == uid else {
            // set updates the volatile domain before synchronize returns. Restore
            // that domain too, so a failed restore cannot apply a new UID locally.
            if let previous { userDefaults.set(previous, forKey: keyUserId) }
            else { userDefaults.removeObject(forKey: keyUserId) }
            _ = userDefaults.synchronize()
            throw GravityUserIdError.storageWriteFailed
        }
    }

    func removeUserId() throws {
        identityLock.lock(); defer { identityLock.unlock() }
        // Remove corrupt values too, even though getUserId treats them as absent.
        guard userDefaults.object(forKey: keyUserId) != nil else { return }
        userDefaults.removeObject(forKey: keyUserId)
        guard userDefaults.synchronize(), userDefaults.object(forKey: keyUserId) == nil else {
            throw GravityUserIdError.storageRemovalFailed
        }
    }

    /// Explicit identity boundaries rotate this token in the same defaults
    /// synchronization as the UID. Server UID echoes do not rotate it.
    var needsIdentityPersistence: Bool {
        tokenLock.lock(); defer { tokenLock.unlock() }; return cachedEventToken == nil
    }

    var eventIdentityToken: String? {
        tokenLock.lock(); defer { tokenLock.unlock() }; return cachedEventToken
    }

    func restoreUserId(_ uid: String) throws {
        try changeIdentity(uid: uid)
    }

    func resetUserId() throws {
        try changeIdentity(uid: nil)
    }

    private func changeIdentity(uid: String?) throws {
        identityLock.lock(); defer { identityLock.unlock() }
        lifetimeUnavailable = true
        tokenLock.lock(); cachedEventToken = nil; tokenLock.unlock()
        let previous = userDefaults.object(forKey: keyUserId)
        let previousToken = userDefaults.object(forKey: keyEventIdentity)
        let unchanged = uid.map { $0 == getUserId() } ?? (previous == nil)
        let nextToken = UUID().uuidString
        userDefaults.set(nextToken, forKey: keyEventIdentity)
        if let uid { userDefaults.set(uid, forKey: keyUserId) }
        else { userDefaults.removeObject(forKey: keyUserId) }
        let synced = userDefaults.synchronize()
        let matches = uid.map { getUserId() == $0 } ?? (userDefaults.object(forKey: keyUserId) == nil)
        guard synced && matches else {
            reportLifetimeFailure()
            // Preserve origin/main's restore rollback and reset failure semantics.
            // A no-op UID mutation never gains a queue-induced failure.
            if let previousToken { userDefaults.set(previousToken, forKey: keyEventIdentity) }
            else { userDefaults.removeObject(forKey: keyEventIdentity) }
            if uid != nil {
                if let previous { userDefaults.set(previous, forKey: keyUserId) }
                else { userDefaults.removeObject(forKey: keyUserId) }
                _ = userDefaults.synchronize()
            }
            if unchanged {
                return
            }
            throw uid == nil ? GravityUserIdError.storageRemovalFailed : GravityUserIdError.storageWriteFailed
        }
        // A refused token alone never changes the UID API result. Keep binding
        // disabled and retry on the next server echo, including an unchanged UID.
        lifetimeUnavailable = userDefaults.object(forKey: keyEventIdentity) as? String != nextToken
        tokenLock.lock(); cachedEventToken = lifetimeUnavailable ? nil : nextToken; tokenLock.unlock()
        if lifetimeUnavailable { reportLifetimeFailure() }
    }

    private func reportLifetimeFailure() {
        Task { @MainActor in
            GravityLogger.e("EventQueue", "Lifetime persistence failed; binding remains disabled until storage recovers", sendToBack: false)
        }
    }

    func getUserId() -> String? {
        identityLock.lock(); defer { identityLock.unlock() }
        // string(forKey:) also coerces numbers and booleans into strings.
        return userDefaults.object(forKey: keyUserId) as? String
    }

    func setDeviceId(_ uid: String) {
        userDefaults.set(uid, forKey: keyDeviceId)
    }

    func getDeviceId() -> String? {
        // string(forKey:) also coerces numbers and booleans into strings.
        return userDefaults.object(forKey: keyDeviceId) as? String
    }
}
