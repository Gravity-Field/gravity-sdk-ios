import Foundation

/// Guest tokens per section and uid. Concurrent callers for the same pair share one registration,
/// which keeps running when a caller gives up waiting.
internal actor GuestSessions {

    private let api: ShoppingApi
    private let storage: GuestSessionStorage
    private var registrations: [String: Task<AssistantApiResult<GuestSession>, Never>] = [:]

    init(api: ShoppingApi, storage: GuestSessionStorage) {
        self.api = api
        self.storage = storage
    }

    func token(section: String, uid: String) async -> AssistantApiResult<String> {
        let key = Self.key(section, uid)
        if let session = storage.read(key) { return .success(session.accessToken) }

        let registration = registrations[key] ?? startRegistration(key: key, section: section, uid: uid)
        switch await registration.value {
        case let .success(session): return .success(session.accessToken)
        case let .failure(failure): return .failure(failure)
        }
    }

    /// Id of the stored session, or nil if there is none.
    func sessionId(section: String, uid: String) -> String? {
        storage.read(Self.key(section, uid))?.sessionId
    }

    /// Drops the session rejected by the service; a newer session of the same pair is kept.
    func drop(section: String, uid: String, rejectedToken: String) {
        storage.remove(Self.key(section, uid), accessToken: rejectedToken)
    }

    private func startRegistration(key: String, section: String, uid: String) -> Task<AssistantApiResult<GuestSession>, Never> {
        let registration = Task { await self.register(key: key, section: section, uid: uid) }
        registrations[key] = registration
        return registration
    }

    private func register(key: String, section: String, uid: String) async -> AssistantApiResult<GuestSession> {
        let result = await api.registerGuest(tenantId: section, resourceId: uid)
        if case let .success(session) = result { storage.write(key, session) }
        registrations[key] = nil
        return result
    }

    private static func key(_ section: String, _ uid: String) -> String {
        "\(section)\u{0}\(uid)"
    }
}
