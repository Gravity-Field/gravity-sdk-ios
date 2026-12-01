import Foundation
import XCTest
@testable import GravitySDK

func assistantJson(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

let emptyGenerateResponse = ShoppingGenerateResponse.fromJson(assistantJson(#"{"response":{"contents":[]}}"#))

func httpFailure<Value>(_ status: Int, _ serverCode: String? = nil) -> AssistantApiResult<Value> {
    .failure(AssistantApiFailure(
        status == 401 || status == 403 ? .unauthorized : .server,
        status: status,
        serverCode: serverCode
    ))
}

/// Polls `condition` until it holds or the timeout passes.
func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        try? await Task.sleep(nanoseconds: 1_000_000)
    }
}

/// Suspends callers until `open`; an open gate lets everyone through.
final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isOpen {
                lock.unlock()
                continuation.resume()
                return
            }
            waiters.append(continuation)
            lock.unlock()
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let waiting = waiters
        waiters.removeAll()
        lock.unlock()
        waiting.forEach { $0.resume() }
    }
}

/// Issues `token-N` for the N-th registration; other answers are queued by the test.
final class FakeShoppingApi: ShoppingApi, @unchecked Sendable {

    private let lock = NSLock()

    private var registrationCount = 0
    var registrationGate: AsyncGate?
    var failRegistrations = 0

    var generateAnswers: [AssistantApiResult<ShoppingGenerateResponse>] = []
    private(set) var generateCalls: [(request: ShoppingGenerateRequest, token: String)] = []

    var feedbackAnswers: [AssistantApiResult<AssistantReaction>] = []
    private(set) var feedbackCalls: [(request: ShoppingFeedbackRequest, token: String)] = []

    var historyAnswers: [AssistantApiResult<ShoppingHistory>] = []
    private(set) var historyCalls: [(request: ShoppingHistoryRequest, token: String)] = []

    var dialogsAnswers: [AssistantApiResult<ShoppingDialogsPage>] = []
    private(set) var dialogsCalls: [(cursor: String?, token: String)] = []

    var registrations: Int { locked { registrationCount } }

    func registerGuest(tenantId: String, resourceId: String) async -> AssistantApiResult<GuestSession> {
        let number = locked { () -> Int in
            registrationCount += 1
            return registrationCount
        }
        await registrationGate?.wait()
        if number <= failRegistrations { return httpFailure(503) }
        return .success(GuestSession(sessionId: "session-\(number)", accessToken: "token-\(number)", resourceId: resourceId))
    }

    func generate(_ request: ShoppingGenerateRequest, token: String) async -> AssistantApiResult<ShoppingGenerateResponse> {
        locked {
            generateCalls.append((request, token))
            return generateAnswers.removeFirst()
        }
    }

    func feedback(_ request: ShoppingFeedbackRequest, token: String) async -> AssistantApiResult<AssistantReaction> {
        locked {
            feedbackCalls.append((request, token))
            return feedbackAnswers.removeFirst()
        }
    }

    func history(_ request: ShoppingHistoryRequest, token: String) async -> AssistantApiResult<ShoppingHistory> {
        locked {
            historyCalls.append((request, token))
            return historyAnswers.removeFirst()
        }
    }

    func dialogs(limit: Int, cursor: String?, token: String) async -> AssistantApiResult<ShoppingDialogsPage> {
        locked {
            dialogsCalls.append((cursor, token))
            return dialogsAnswers.removeFirst()
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

final class MemorySessionStorage: GuestSessionStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var storedSessions: [String: GuestSession] = [:]

    var sessions: [String: GuestSession] {
        lock.lock(); defer { lock.unlock() }
        return storedSessions
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        storedSessions.removeAll()
    }

    func read(_ key: String) -> GuestSession? {
        lock.lock(); defer { lock.unlock() }
        return storedSessions[key]
    }

    func write(_ key: String, _ session: GuestSession) {
        lock.lock(); defer { lock.unlock() }
        storedSessions[key] = session
    }

    func remove(_ key: String, accessToken: String) {
        lock.lock(); defer { lock.unlock() }
        if storedSessions[key]?.accessToken == accessToken { storedSessions[key] = nil }
    }
}

final class MemoryResumeStorage: ResumeBindingStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var storedBindings: [String: ResumeBinding] = [:]

    var bindings: [String: ResumeBinding] {
        lock.lock(); defer { lock.unlock() }
        return storedBindings
    }

    func read(_ key: String) -> ResumeBinding? {
        lock.lock(); defer { lock.unlock() }
        return storedBindings[key]
    }

    func write(_ key: String, _ binding: ResumeBinding) {
        lock.lock(); defer { lock.unlock() }
        storedBindings[key] = binding
    }

    func remove(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        storedBindings[key] = nil
    }
}

/// Holds the first read with its result until `release`; later reads pass through.
final class StalledReadStorage: GuestSessionStorage, @unchecked Sendable {
    private let storage = MemorySessionStorage()
    private let released = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var reads = 0

    /// Whether the first read has taken its result and is waiting for `release`.
    var isStalled: Bool {
        lock.lock(); defer { lock.unlock() }
        return reads > 0
    }

    func release() {
        released.signal()
    }

    func read(_ key: String) -> GuestSession? {
        let session = storage.read(key)
        lock.lock()
        reads += 1
        let isFirst = reads == 1
        lock.unlock()
        if isFirst { _ = released.wait(timeout: .now() + 5) }
        return session
    }

    func write(_ key: String, _ session: GuestSession) {
        storage.write(key, session)
    }

    func remove(_ key: String, accessToken: String) {
        storage.remove(key, accessToken: accessToken)
    }
}

/// Returns queued tokens and records each forceRefresh flag.
final class FakeTokenProvider: AssistantTokenProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String]
    private var forceRefreshes: [Bool] = []

    init(_ tokens: String...) {
        self.tokens = tokens
    }

    var requests: [Bool] {
        lock.lock(); defer { lock.unlock() }
        return forceRefreshes
    }

    func getAccessToken(forceRefresh: Bool) async throws -> String {
        next(forceRefresh: forceRefresh)
    }

    private func next(forceRefresh: Bool) -> String {
        lock.lock(); defer { lock.unlock() }
        forceRefreshes.append(forceRefresh)
        return tokens.removeFirst()
    }
}
