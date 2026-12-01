import Foundation

/// Guest sessions by section and uid. Calls may block and must not run on the main thread.
internal protocol GuestSessionStorage: AnyObject {

    func read(_ key: String) -> GuestSession?

    func write(_ key: String, _ session: GuestSession)

    /// Removes the session only if it still holds `accessToken`.
    func remove(_ key: String, accessToken: String)
}

/// Dialog to resume after a restart; `sessionId` binds a guest dialog to its session.
internal struct ResumeBinding: Equatable, Codable {
    let threadId: String
    let updatedAt: Date
    let sessionId: String?
}

/// Resume bindings by section, uid and access mode. Calls may block and must not run on the main thread.
internal protocol ResumeBindingStorage: AnyObject {

    func read(_ key: String) -> ResumeBinding?

    func write(_ key: String, _ binding: ResumeBinding)

    func remove(_ key: String)
}

/// Process-wide guest sessions kept in the Keychain; while it is unavailable, only in memory.
internal final class AssistantSessionStore: GuestSessionStorage {

    static let shared = AssistantSessionStore()

    private let prefix = "guest:"
    private let keychain = AssistantKeychain.shared
    private let lock = NSLock()
    private var memory: [String: GuestSession] = [:]

    private init() {}

    func read(_ key: String) -> GuestSession? {
        lock.lock(); defer { lock.unlock() }
        return readLocked(key)
    }

    func write(_ key: String, _ session: GuestSession) {
        lock.lock(); defer { lock.unlock() }
        memory[key] = session
        if let data = try? JSONEncoder().encode(session), let json = String(data: data, encoding: .utf8) {
            keychain.write(prefix + key, json)
        }
    }

    func remove(_ key: String, accessToken: String) {
        lock.lock(); defer { lock.unlock() }
        guard readLocked(key)?.accessToken == accessToken else { return }
        memory[key] = nil
        keychain.remove(prefix + key)
    }

    private func readLocked(_ key: String) -> GuestSession? {
        if let session = memory[key] { return session }
        guard let stored = keychain.read(prefix + key) else { return nil }
        guard let session = try? JSONDecoder().decode(GuestSession.self, from: Data(stored.utf8)) else {
            keychain.remove(prefix + key)
            return nil
        }
        memory[key] = session
        return session
    }
}

/// Process-wide resume bindings kept in the Keychain; while it is unavailable, only in memory.
internal final class AssistantResumeStore: ResumeBindingStorage {

    static let shared = AssistantResumeStore()

    private let prefix = "resume:"
    private let keychain = AssistantKeychain.shared
    private let lock = NSLock()
    private var memory: [String: ResumeBinding] = [:]

    private init() {}

    func read(_ key: String) -> ResumeBinding? {
        lock.lock(); defer { lock.unlock() }
        if let binding = memory[key] { return binding }
        guard let stored = keychain.read(prefix + key) else { return nil }
        guard let binding = try? JSONDecoder().decode(ResumeBinding.self, from: Data(stored.utf8)) else {
            keychain.remove(prefix + key)
            return nil
        }
        memory[key] = binding
        return binding
    }

    func write(_ key: String, _ binding: ResumeBinding) {
        lock.lock(); defer { lock.unlock() }
        memory[key] = binding
        if let data = try? JSONEncoder().encode(binding), let json = String(data: data, encoding: .utf8) {
            keychain.write(prefix + key, json)
        }
    }

    func remove(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        memory[key] = nil
        keychain.remove(prefix + key)
    }
}
