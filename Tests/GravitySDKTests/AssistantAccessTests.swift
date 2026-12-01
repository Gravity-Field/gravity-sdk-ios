import Foundation
import XCTest
@testable import GravitySDK

final class GuestSessionsTests: XCTestCase {

    private let api = FakeShoppingApi()
    private let storage = MemorySessionStorage()
    private lazy var guests = GuestSessions(api: api, storage: storage)

    func testConcurrentCallersShareOneRegistration() async {
        let gate = AsyncGate()
        api.registrationGate = gate
        let guests = self.guests

        let callers = (0..<5).map { _ in Task { await guests.token(section: "section", uid: "uid") } }
        try? await Task.sleep(nanoseconds: 200_000_000)
        gate.open()

        for caller in callers {
            let token = await caller.value
            XCTAssertEqual(token, .success("token-1"))
        }
        XCTAssertEqual(api.registrations, 1)
    }

    func testStoredSessionIsReused() async {
        _ = await guests.token(section: "section", uid: "uid")
        let second = await guests.token(section: "section", uid: "uid")

        XCTAssertEqual(second, .success("token-1"))
        XCTAssertEqual(api.registrations, 1)
    }

    func testSessionsAreSeparatedBySectionAndUid() async {
        let first = await guests.token(section: "section", uid: "uid-1")
        let second = await guests.token(section: "section", uid: "uid-2")
        let third = await guests.token(section: "other", uid: "uid-1")

        XCTAssertEqual(first, .success("token-1"))
        XCTAssertEqual(second, .success("token-2"))
        XCTAssertEqual(third, .success("token-3"))
    }

    func testLateRejectionOfOldTokenKeepsNewSession() async {
        _ = await guests.token(section: "section", uid: "uid")
        await guests.drop(section: "section", uid: "uid", rejectedToken: "token-1")
        let renewed = await guests.token(section: "section", uid: "uid")
        XCTAssertEqual(renewed, .success("token-2"))

        await guests.drop(section: "section", uid: "uid", rejectedToken: "token-1")

        let kept = await guests.token(section: "section", uid: "uid")
        XCTAssertEqual(kept, .success("token-2"))
        XCTAssertEqual(api.registrations, 2)
    }

    func testFailedRegistrationIsNotKept() async {
        api.failRegistrations = 1

        let failed = await guests.token(section: "section", uid: "uid")
        guard case .failure = failed else { return XCTFail("Expected a failure, got \(failed)") }
        let retried = await guests.token(section: "section", uid: "uid")
        XCTAssertEqual(retried, .success("token-2"))
    }

    func testRegistrationOutlivesCallerThatStoppedWaiting() async {
        let gate = AsyncGate()
        api.registrationGate = gate
        let guests = self.guests

        let abandoned = await PreparationDeadline.run(timeout: 0.1) {
            await guests.token(section: "section", uid: "uid")
        }
        XCTAssertNil(abandoned)
        gate.open()

        let token = await guests.token(section: "section", uid: "uid")
        XCTAssertEqual(token, .success("token-1"))
        XCTAssertEqual(api.registrations, 1)
    }
}

final class AssistantAccessManagerTests: XCTestCase {

    private let api = FakeShoppingApi()
    private let storage = MemorySessionStorage()
    private lazy var access = AssistantAccessManager(guests: GuestSessions(api: api, storage: storage))

    private let guest = AssistantAccessOwner(section: "demo-section", uid: "uid-123", access: .guest)

    private let request = ShoppingFeedbackRequest(
        tenantId: "demo-section",
        resourceId: "uid-123",
        threadId: "thread-42",
        messageId: "shopping:assistant:answer-1",
        reaction: "like"
    )

    func testSavedReactionIsReturned() async {
        api.feedbackAnswers = [.success(.like)]
        let api = self.api, request = self.request

        let result = await access.execute(guest) { await api.feedback(request, token: $0) }

        guard case let .success(reaction) = result else { return XCTFail("Expected success, got \(result)") }
        XCTAssertEqual(reaction, .like)
        XCTAssertEqual(api.feedbackCalls.map { $0.token }, ["token-1"])
        XCTAssertEqual(api.feedbackCalls.map { $0.request.messageId }, ["shopping:assistant:answer-1"])
    }

    func testRatingIsNotCarriedOverToNewGuestSession() async {
        api.feedbackAnswers = [httpFailure(401, "INVALID_GUEST_TOKEN")]
        let api = self.api, request = self.request

        let result = await access.execute(guest) { await api.feedback(request, token: $0) }

        guard case .failure(_, guestSessionExpired: true) = result else {
            return XCTFail("Expected an expired guest session, got \(result)")
        }
        XCTAssertEqual(api.feedbackCalls.count, 1)
        XCTAssertTrue(storage.sessions.isEmpty)
        let token = await access.token(guest)
        XCTAssertEqual(token, .success("token-2"))
    }

    func testAppTokenIsRefreshedOnceForAnyRequest() async {
        let provider = FakeTokenProvider("old", "new")
        let client = AssistantAccessOwner(section: "demo-section", uid: "uid-123", access: .client(provider))
        api.feedbackAnswers = [httpFailure(401), .success(.like)]
        let api = self.api, request = self.request

        let result = await access.execute(client) { await api.feedback(request, token: $0) }

        guard case let .success(reaction) = result else { return XCTFail("Expected success, got \(result)") }
        XCTAssertEqual(reaction, .like)
        XCTAssertEqual(api.feedbackCalls.map { $0.token }, ["old", "new"])
    }
}

final class AssistantSenderTests: XCTestCase {

    private let api = FakeShoppingApi()
    private let storage = MemorySessionStorage()
    private lazy var sender = AssistantSender(
        api: api,
        access: AssistantAccessManager(guests: GuestSessions(api: api, storage: storage))
    )

    private let request = ShoppingGenerateRequest(
        threadId: "thread-42",
        resourceId: "uid-123",
        messages: [ShoppingMessage(role: "user", content: "Есть варианты подешевле?")],
        runtimeContext: ShoppingRuntimeContext(tenantId: "demo-section", uid: "uid-123", ctx: nil),
        trafficType: "test"
    )

    private let guest = AssistantAccessOwner(section: "demo-section", uid: "uid-123", access: .guest)

    private func client(_ provider: FakeTokenProvider) -> AssistantAccessOwner {
        AssistantAccessOwner(section: "demo-section", uid: "uid-123", access: .client(provider))
    }

    func testClientTokenIsRefreshedOnceAndTheSameBodyIsResent() async {
        let provider = FakeTokenProvider("old", "new")
        api.generateAnswers = [httpFailure(401), .success(emptyGenerateResponse)]

        let result = await sender.send(client(provider), request)

        guard case .success = result else { return XCTFail("Expected success, got \(result)") }
        XCTAssertNil(result.replacedThreadId)
        XCTAssertEqual(provider.requests, [false, true])
        XCTAssertEqual(api.generateCalls.map { $0.token }, ["old", "new"])
        XCTAssertEqual(api.generateCalls.map { $0.request.threadId }, ["thread-42", "thread-42"])
    }

    func testSecondClientRejectionFails() async {
        let provider = FakeTokenProvider("old", "new")
        api.generateAnswers = [httpFailure(401), httpFailure(401)]

        let result = await sender.send(client(provider), request)

        guard case let .failure(failure, _) = result else { return XCTFail("Expected failure, got \(result)") }
        XCTAssertEqual(failure.code, .unauthorized)
        XCTAssertEqual(api.generateCalls.count, 2)
        XCTAssertEqual(provider.requests, [false, true])
    }

    func testEmptyClientTokenFailsWithoutRequest() async {
        let result = await sender.send(client(FakeTokenProvider(" ")), request)

        guard case let .failure(failure, _) = result else { return XCTFail("Expected failure, got \(result)") }
        XCTAssertEqual(failure.code, .unauthorized)
        XCTAssertTrue(api.generateCalls.isEmpty)
    }

    func testForbiddenIsNotRetried() async {
        let provider = FakeTokenProvider("token")
        api.generateAnswers = [httpFailure(403)]

        let result = await sender.send(client(provider), request)

        guard case let .failure(failure, _) = result else { return XCTFail("Expected failure, got \(result)") }
        XCTAssertEqual(failure.status, 403)
        XCTAssertEqual(api.generateCalls.count, 1)
        XCTAssertEqual(provider.requests, [false])
    }

    func testExpiredGuestSessionIsReplacedAndQuestionResentInNewThread() async {
        api.generateAnswers = [httpFailure(401, "INVALID_GUEST_TOKEN"), .success(emptyGenerateResponse)]

        let result = await sender.send(guest, request)

        guard case .success = result, let newThreadId = result.replacedThreadId else {
            return XCTFail("Expected success in a new thread, got \(result)")
        }
        XCTAssertNotEqual(newThreadId, request.threadId)
        XCTAssertEqual(api.generateCalls.map { $0.token }, ["token-1", "token-2"])
        XCTAssertEqual(api.generateCalls.map { $0.request.threadId }, ["thread-42", newThreadId])
        XCTAssertEqual(storage.sessions.values.map(\.accessToken), ["token-2"])
    }

    func testGuestSessionIsReplacedOnlyOnce() async {
        api.generateAnswers = [httpFailure(401), httpFailure(401)]

        let result = await sender.send(guest, request)

        guard case .failure = result else { return XCTFail("Expected failure, got \(result)") }
        XCTAssertNotNil(result.replacedThreadId)
        XCTAssertEqual(api.generateCalls.count, 2)
        XCTAssertEqual(api.registrations, 2)
    }

    func testMissingGuestTokenKeepsStoredSession() async {
        api.generateAnswers = [httpFailure(401, "GUEST_TOKEN_REQUIRED")]

        let result = await sender.send(guest, request)

        guard case .failure = result else { return XCTFail("Expected failure, got \(result)") }
        XCTAssertNil(result.replacedThreadId)
        XCTAssertEqual(api.generateCalls.count, 1)
        XCTAssertEqual(storage.sessions.values.map(\.accessToken), ["token-1"])
    }
}

final class AssistantResumerTests: XCTestCase {

    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1)
    }

    private let api = FakeShoppingApi()
    private let sessions = MemorySessionStorage()
    private let bindings = MemoryResumeStorage()
    private let clock = Clock()
    private lazy var access = AssistantAccessManager(guests: GuestSessions(api: api, storage: sessions))
    private lazy var resumer = AssistantResumer(api: api, access: access, bindings: bindings) { [clock] in clock.now }

    private let guest = AssistantAccessOwner(section: "demo-section", uid: "uid-123", access: .guest)
    private let client = AssistantAccessOwner(
        section: "demo-section",
        uid: "uid-123",
        access: .client(FakeTokenProvider("app-token"))
    )

    private let ttl: Int64 = 24 * 60 * 60 * 1000

    func testGuestBindingKeepsThreadAndSession() async {
        _ = await access.token(guest)
        await resumer.save(guest, threadId: "thread-42")
        clock.now.addTimeInterval(Double(ttl) / 1000)

        let binding = await resumer.binding(guest, ttlMillis: ttl)
        XCTAssertEqual(binding, ResumeBinding(threadId: "thread-42", updatedAt: Date(timeIntervalSince1970: 1), sessionId: "session-1"))
    }

    func testExpiredBindingIsRemoved() async {
        _ = await access.token(guest)
        await resumer.save(guest, threadId: "thread-42")
        clock.now.addTimeInterval(Double(ttl + 1) / 1000)

        let binding = await resumer.binding(guest, ttlMillis: ttl)
        XCTAssertNil(binding)
        XCTAssertTrue(bindings.bindings.isEmpty)
    }

    func testBindingOfAnotherGuestSessionIsRemoved() async {
        _ = await access.token(guest)
        await resumer.save(guest, threadId: "thread-42")
        sessions.clear()
        _ = await access.token(guest)

        let binding = await resumer.binding(guest, ttlMillis: ttl)
        XCTAssertNil(binding)
        XCTAssertTrue(bindings.bindings.isEmpty)
    }

    func testAccessModesHaveSeparateBindings() async {
        await resumer.save(client, threadId: "thread-client")

        let guestBinding = await resumer.binding(guest, ttlMillis: ttl)
        let clientBinding = await resumer.binding(client, ttlMillis: ttl)
        XCTAssertNil(guestBinding)
        XCTAssertEqual(clientBinding, ResumeBinding(threadId: "thread-client", updatedAt: Date(timeIntervalSince1970: 1), sessionId: nil))
    }

    func testClearAfterSlowSaveIsNotUndone() async {
        let stalledSessions = StalledReadStorage()
        let slowResumer = AssistantResumer(
            api: api,
            access: AssistantAccessManager(guests: GuestSessions(api: api, storage: stalledSessions)),
            bindings: bindings
        ) { [clock] in clock.now }
        let guest = self.guest

        let save = Task { await slowResumer.save(guest, threadId: "thread-42") }
        await waitUntil { stalledSessions.isStalled }
        let clear = Task { await slowResumer.clear(guest) }
        try? await Task.sleep(nanoseconds: 200_000_000)
        stalledSessions.release()

        await save.value
        await clear.value
        XCTAssertTrue(bindings.bindings.isEmpty)
    }

    func testLastMessagesAreRequested() async {
        let history = ShoppingHistory(items: [.question(id: "q-1", text: "Нужен рюкзак")])
        api.historyAnswers = [.success(history)]

        let result = await resumer.load(guest, threadId: "thread-42", limit: 30)

        guard case let .loaded(loaded) = result, case let .question(id, text)? = loaded.items.first else {
            return XCTFail("Expected loaded history, got \(result)")
        }
        XCTAssertEqual(id, "q-1")
        XCTAssertEqual(text, "Нужен рюкзак")

        let call = api.historyCalls.first
        XCTAssertEqual(api.historyCalls.count, 1)
        XCTAssertEqual(call?.request.tenantId, "demo-section")
        XCTAssertEqual(call?.request.resourceId, "uid-123")
        XCTAssertEqual(call?.request.threadId, "thread-42")
        XCTAssertEqual(call?.request.paginationMode, "backward")
        XCTAssertEqual(call?.request.limit, 30)
        XCTAssertEqual(call?.token, "token-1")
    }

    func testEmptyHistoryKeepsBinding() async {
        await resumer.save(guest, threadId: "thread-42")
        api.historyAnswers = [.success(ShoppingHistory(items: []))]

        let result = await resumer.load(guest, threadId: "thread-42", limit: 50)

        guard case .empty = result else { return XCTFail("Expected empty history, got \(result)") }
        XCTAssertEqual(bindings.bindings.count, 1)
    }

    func testMissingThreadRemovesBinding() async {
        await resumer.save(guest, threadId: "thread-42")
        api.historyAnswers = [httpFailure(404, "THREAD_NOT_FOUND")]

        let result = await resumer.load(guest, threadId: "thread-42", limit: 50)

        guard case .notFound(sessionExpired: false) = result else { return XCTFail("Expected not found, got \(result)") }
        XCTAssertTrue(bindings.bindings.isEmpty)
    }

    func testExpiredGuestSessionRemovesBindingWithoutRetry() async {
        _ = await access.token(guest)
        await resumer.save(guest, threadId: "thread-42")
        api.historyAnswers = [httpFailure(401, "INVALID_GUEST_TOKEN")]

        let result = await resumer.load(guest, threadId: "thread-42", limit: 50)

        guard case .notFound(sessionExpired: true) = result else { return XCTFail("Expected expired session, got \(result)") }
        XCTAssertEqual(api.historyCalls.count, 1)
        XCTAssertTrue(bindings.bindings.isEmpty)
        XCTAssertTrue(sessions.sessions.isEmpty)
    }

    func testTemporaryFailureKeepsBinding() async {
        await resumer.save(guest, threadId: "thread-42")
        api.historyAnswers = [httpFailure(503)]

        let result = await resumer.load(guest, threadId: "thread-42", limit: 50)

        guard case let .failed(failure) = result else { return XCTFail("Expected failure, got \(result)") }
        XCTAssertEqual(failure.status, 503)
        XCTAssertEqual(bindings.bindings.count, 1)
    }
}
