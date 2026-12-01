import Foundation

/// Section, uid and access mode that a Shopping API token belongs to.
internal struct AssistantAccessOwner: Equatable {
    let section: String
    let uid: String
    let access: AssistantAccess
}

/// Result of a Shopping API call made with a token.
internal enum AuthorizedResult<Value> {

    case success(Value)

    /// `guestSessionExpired` means the guest session was rejected and dropped; the next token belongs to a new one.
    case failure(AssistantApiFailure, guestSessionExpired: Bool = false)
}

/// Issues Shopping API tokens: guest sessions registered by the SDK or tokens from the app provider.
internal final class AssistantAccessManager {

    static let instance = AssistantAccessManager(
        guests: GuestSessions(api: AssistantRepository.instance, storage: AssistantSessionStore.shared)
    )

    private static let TAG = "AssistantAccess"
    private static let httpUnauthorized = 401

    /// The request had no guest token; a configuration error that keeps the stored session.
    private static let guestTokenRequired = "GUEST_TOKEN_REQUIRED"

    private let guests: GuestSessions

    init(guests: GuestSessions) {
        self.guests = guests
    }

    func token(_ owner: AssistantAccessOwner) async -> AssistantApiResult<String> {
        switch owner.access {
        case .guest: return await guests.token(section: owner.section, uid: owner.uid)
        case let .client(provider): return await clientToken(provider, forceRefresh: false)
        }
    }

    /// Id of the current guest session; nil for app tokens or when no session is stored.
    func guestSessionId(_ owner: AssistantAccessOwner) async -> String? {
        guard owner.access == .guest else { return nil }
        return await guests.sessionId(section: owner.section, uid: owner.uid)
    }

    /// Runs `call` with a token for `owner`. On 401 an app token is refreshed once and `call`
    /// is repeated; a guest session is dropped and the caller decides how to continue.
    func execute<Value>(
        _ owner: AssistantAccessOwner,
        _ call: (String) async -> AssistantApiResult<Value>
    ) async -> AuthorizedResult<Value> {
        let token: String
        switch await self.token(owner) {
        case let .success(value): token = value
        case let .failure(failure): return .failure(failure)
        }

        let first = await call(token)
        guard case let .failure(failure) = first, failure.status == Self.httpUnauthorized else {
            return authorized(first)
        }

        switch owner.access {
        case let .client(provider):
            GravityLogger.i(prefix: Self.TAG, "App token is rejected, requesting a new one")
            switch await clientToken(provider, forceRefresh: true) {
            case let .success(refreshed): return authorized(await call(refreshed))
            case let .failure(refreshFailure): return .failure(refreshFailure)
            }

        case .guest:
            if failure.serverCode == Self.guestTokenRequired {
                GravityLogger.e(Self.TAG, "Shopping API reports a missing guest token")
                return .failure(failure)
            }
            GravityLogger.i(prefix: Self.TAG, "Guest session expired")
            await guests.drop(section: owner.section, uid: owner.uid, rejectedToken: token)
            return .failure(failure, guestSessionExpired: true)
        }
    }

    private func authorized<Value>(_ result: AssistantApiResult<Value>) -> AuthorizedResult<Value> {
        switch result {
        case let .success(value): return .success(value)
        case let .failure(failure): return .failure(failure)
        }
    }

    private func clientToken(_ provider: AssistantTokenProvider, forceRefresh: Bool) async -> AssistantApiResult<String> {
        let code: AssistantErrorCode
        do {
            let token = try await provider.getAccessToken(forceRefresh: forceRefresh)
            if token.nonBlank != nil { return .success(token) }
            GravityLogger.i(prefix: Self.TAG, "Token provider returned an empty token")
            code = .unauthorized
        } catch {
            // Only the caller's own cancellation ends the call quietly; a provider's internal timeout is its failure.
            if Task.isCancelled { return .failure(AssistantApiFailure(.network)) }
            switch error {
            case is CancellationError:
                GravityLogger.i(prefix: Self.TAG, "Token provider timed out")
                code = .timeout
            case is URLError:
                GravityLogger.i(prefix: Self.TAG, "Token provider failed: \(type(of: error))")
                code = .network
            default:
                GravityLogger.i(prefix: Self.TAG, "Token provider denied access: \(type(of: error))")
                code = .unauthorized
            }
        }
        return .failure(AssistantApiFailure(code))
    }
}
