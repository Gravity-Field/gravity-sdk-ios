import XCTest
@testable import GravitySDK

final class ChooseBatcherCancellationTests: XCTestCase {
    func testCancellationRacingCompletionDoesNotWaitForCompletionCallback() async throws {
        let clock = BatchClock()
        let completed = expectation(description: "completion returned")
        let taskFinished = expectation(description: "cancelled caller finished")
        let ready = expectation(description: "cancellation handler installed")
        let release = BatchSignal()
        let tasks = BatchRecord<Task<Void, Never>>()
        let batcher = PendingChooseBatcher<String, String>(schedule: clock.schedule) { $0.map(\.input) }
        let id = UUID()
        batcher.enqueue(id: id, input: "a", key: "a", group: "g", presentation: false) { _ in
            let cancelled = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                tasks.values[0].cancel()
                cancelled.signal()
            }
            // A timeout releases the callback even on the broken implementation.
            XCTAssertEqual(cancelled.wait(timeout: .now() + 1), .success,
                           "Cancellation must finish while a completion callback is running")
            completed.fulfill()
        }
        tasks.append(Task.detached {
            await withTaskCancellationHandler(operation: {
                ready.fulfill()
                await release.wait()
            }, onCancel: { batcher.cancel(id) })
            taskFinished.fulfill()
        })
        await fulfillment(of: [ready], timeout: 2)
        clock.advance(10)
        await fulfillment(of: [completed], timeout: 3)
        await release.open()
        await fulfillment(of: [taskFinished], timeout: 3)
    }

    func testEveryWaiterExitInvokesCallbacksOutsideTheLock() async {
        for exit in ["cancel", "invalidate", "clear", "dispose", "rejected", "invalidAtFlush"] {
            let clock = BatchClock()
            let completed = expectation(description: exit)
            let batcher = PendingChooseBatcher<String, String>(schedule: clock.schedule) { $0.map(\.input) }
            let id = UUID()
            var valid = true
            batcher.enqueue(id: id, input: "a", key: "a", group: "g", presentation: true,
                            isValid: { valid }) { _ in
                let cancelled = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    batcher.cancel(id)
                    cancelled.signal()
                }
                XCTAssertEqual(cancelled.wait(timeout: .now() + 1), .success, exit)
                completed.fulfill()
            }
            switch exit {
            case "cancel": batcher.cancel(id)
            case "invalidate": batcher.invalidatePresentations()
            case "clear": batcher.clear()
            case "dispose": batcher.dispose()
            case "rejected":
                batcher.clear()
                let rejected = expectation(description: "disposed enqueue")
                batcher.dispose()
                batcher.enqueue(id: UUID(), input: "b", key: "b", group: "g", presentation: false) { _ in
                    let cancelled = DispatchSemaphore(value: 0)
                    DispatchQueue.global().async { batcher.cancel(id); cancelled.signal() }
                    XCTAssertEqual(cancelled.wait(timeout: .now() + 1), .success, exit)
                    rejected.fulfill()
                }
                await fulfillment(of: [rejected], timeout: 2)
            default: valid = false; clock.advance(10)
            }
            await fulfillment(of: [completed], timeout: 2)
        }
    }
}
