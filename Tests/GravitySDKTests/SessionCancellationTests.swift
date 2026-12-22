import XCTest
@testable import GravitySDK

private final class CancellationStorage: UserIdStorage {
    func getUserId() -> String? { "stored" }
    func setUserId(_ uid: String) throws {}
    func removeUserId() throws {}
}

final class SessionCancellationTests: XCTestCase {
    func testCancelledWaitersFinishBeforeInitializer() async throws {
        let state = SessionManager(storage: CancellationStorage())
        let owner = try await state.beginRequest(customUser: nil, generation: state.generation)
        let getterDone = expectation(description: "Cancelled getter released")
        let requestDone = expectation(description: "Cancelled request released")
        let getter = Task {
            let value = await state.getUserId()
            XCTAssertNil(value)
            getterDone.fulfill()
        }
        let request = Task {
            do {
                _ = try await state.beginRequest(customUser: nil, generation: state.generation)
                XCTFail("Cancelled request must not start")
            } catch { XCTAssertTrue(error is CancellationError) }
            requestDone.fulfill()
        }
        getter.cancel()
        request.cancel()
        await fulfillment(of: [getterDone, requestDone], timeout: 1)
        state.finish(owner)
        await getter.value
        await request.value
    }

    /// Resuming a task waits for its running cancellation handler, and that handler takes the session lock.
    @available(iOS 18.0, *)
    func testEveryWaiterIsResumedOutsideTheLock() async throws {
        for exit in ["finish", "cancel", "new user", "reset"] {
            let state = SessionManager(storage: CancellationStorage())
            let owner = try await state.beginRequest(customUser: nil, generation: state.generation)
            let executor = ResumeObserver()
            let waiter = Task(executorPreference: executor) {
                _ = try? await state.beginRequest(customUser: nil, generation: state.generation)
            }
            while state.parkedRequestCount == 0 { try await Task.sleep(nanoseconds: 1_000_000) }
            let resumed = TestRequestRecorder<Bool>()
            executor.onResume = {
                let lockIsFree = DispatchSemaphore(value: 0)
                DispatchQueue.global().async { _ = state.generation; lockIsFree.signal() }
                resumed.append(lockIsFree.wait(timeout: .now() + 1) == .success)
            }
            switch exit {
            case "finish": state.finish(owner)
            case "cancel": waiter.cancel()
            case "new user": state.invalidate(previous: nil, next: "user")
            default: try state.resetUser()
            }
            executor.onResume = nil
            state.finish(owner)
            waiter.cancel()
            await waiter.value
            XCTAssertEqual(resumed.values, [true], exit)
        }
    }
}

/// `CheckedContinuation.resume` enqueues the task on this executor before it returns.
@available(iOS 18.0, *)
private final class ResumeObserver: TaskExecutor, @unchecked Sendable {
    private let queue = DispatchQueue(label: "resume-observer")
    var onResume: (() -> Void)?
    func enqueue(_ job: consuming ExecutorJob) {
        onResume?()
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}
