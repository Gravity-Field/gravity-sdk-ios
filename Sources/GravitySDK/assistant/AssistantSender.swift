import Foundation

/// Result of sending a question. `replacedThreadId` is set when an expired guest session was replaced.
internal enum AssistantSendResult {

    case success(ShoppingGenerateResponse, replacedThreadId: String? = nil)

    case failure(AssistantApiFailure, replacedThreadId: String? = nil)

    var replacedThreadId: String? {
        switch self {
        case let .success(_, threadId), let .failure(_, threadId): return threadId
        }
    }
}

/// Sends questions; after an expired guest session the question is resent once in a new thread.
internal final class AssistantSender {

    private static let TAG = "AssistantSender"

    private let api: ShoppingApi
    private let access: AssistantAccessManager

    init(api: ShoppingApi, access: AssistantAccessManager) {
        self.api = api
        self.access = access
    }

    func send(_ owner: AssistantAccessOwner, _ request: ShoppingGenerateRequest) async -> AssistantSendResult {
        let api = self.api
        let first = await access.execute(owner) { token in await api.generate(request, token: token) }
        guard case .failure(_, guestSessionExpired: true) = first else { return sendResult(first) }

        GravityLogger.i(prefix: Self.TAG, "Resending the question in a new guest session")
        var resent = request
        resent.threadId = UUID().uuidString
        let second = await access.execute(owner) { token in await api.generate(resent, token: token) }
        return sendResult(second, replacedThreadId: resent.threadId)
    }

    private func sendResult(
        _ result: AuthorizedResult<ShoppingGenerateResponse>,
        replacedThreadId: String? = nil
    ) -> AssistantSendResult {
        switch result {
        case let .success(response): return .success(response, replacedThreadId: replacedThreadId)
        case let .failure(failure, _): return .failure(failure, replacedThreadId: replacedThreadId)
        }
    }
}
