import Foundation

/// Outcome of loading a dialog from history.
internal enum HistoryLoadResult {

    case loaded(ShoppingHistory)

    /// The thread has no messages yet; it can still be continued.
    case empty

    /// The thread or, with `sessionExpired`, its guest session is gone; the binding was removed.
    case notFound(sessionExpired: Bool)

    /// Temporary failure; the thread can be loaded again.
    case failed(AssistantApiFailure)
}

/// Keeps the dialog to resume after a restart, per section, uid and access mode, and loads its history.
internal actor AssistantResumer {

    private static let TAG = "AssistantResume"
    private static let httpNotFound = 404
    private static let backward = "backward"

    private let api: ShoppingApi
    private let access: AssistantAccessManager
    private let bindings: ResumeBindingStorage
    private let clock: () -> Date

    /// Last queued binding operation. Each one starts after it, so a late write cannot undo a newer change.
    private var tail: Task<Void, Never>?

    init(
        api: ShoppingApi,
        access: AssistantAccessManager,
        bindings: ResumeBindingStorage,
        clock: @escaping () -> Date = { Date() }
    ) {
        self.api = api
        self.access = access
        self.bindings = bindings
        self.clock = clock
    }

    /// The binding of `owner` if it has not expired and belongs to the current guest session; otherwise it is removed.
    func binding(_ owner: AssistantAccessOwner, ttlMillis: Int64) async -> ResumeBinding? {
        await serialized { [self] in
            let key = Self.key(owner)
            guard let binding = bindings.read(key) else { return nil }

            let ageMillis = Int64(clock().timeIntervalSince(binding.updatedAt) * 1000)
            let expired = ageMillis > ttlMillis
            let otherSession = await binding.sessionId != access.guestSessionId(owner)
            if !expired && !otherSession { return binding }

            GravityLogger.i(
                prefix: Self.TAG,
                expired ? "Dialog to resume has expired" : "Dialog to resume belongs to another session"
            )
            bindings.remove(key)
            return nil
        }
    }

    func save(_ owner: AssistantAccessOwner, threadId: String) async {
        await serialized { [self] in
            let binding = ResumeBinding(
                threadId: threadId,
                updatedAt: clock(),
                sessionId: await access.guestSessionId(owner)
            )
            bindings.write(Self.key(owner), binding)
        }
    }

    func clear(_ owner: AssistantAccessOwner) async {
        await serialized { [self] in bindings.remove(Self.key(owner)) }
    }

    /// Loads the last `limit` messages of `threadId`; a missing thread or an expired guest session removes the binding.
    func load(_ owner: AssistantAccessOwner, threadId: String, limit: Int) async -> HistoryLoadResult {
        let request = ShoppingHistoryRequest(
            tenantId: owner.section,
            resourceId: owner.uid,
            threadId: threadId,
            paginationMode: Self.backward,
            limit: limit
        )

        let api = self.api
        let result = await access.execute(owner) { token in await api.history(request, token: token) }

        switch result {
        case let .success(history):
            return history.items.isEmpty ? .empty : .loaded(history)

        case let .failure(failure, guestSessionExpired):
            guard guestSessionExpired || failure.status == Self.httpNotFound else { return .failed(failure) }
            GravityLogger.i(prefix: Self.TAG, "Dialog is no longer available")
            await clear(owner)
            return .notFound(sessionExpired: guestSessionExpired)
        }
    }

    private func serialized<T>(_ operation: @escaping () async -> T) async -> T {
        let previous = tail
        let task = Task { () -> T in
            await previous?.value
            return await operation()
        }
        tail = Task { _ = await task.value }
        return await task.value
    }

    private static func key(_ owner: AssistantAccessOwner) -> String {
        let mode: String
        switch owner.access {
        case .guest: mode = "guest"
        case .client: mode = "client"
        }
        return "\(owner.section)\u{0}\(owner.uid)\u{0}\(mode)"
    }
}
