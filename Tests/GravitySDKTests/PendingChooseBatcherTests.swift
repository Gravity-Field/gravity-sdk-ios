import XCTest
@testable import GravitySDK

final class PendingChooseBatcherTests: XCTestCase {
    func testProductionWindowIsTenMilliseconds() {
        XCTAssertEqual(PendingChooseBatcher<String, String>.windowMilliseconds, 10)
    }

    func testWindowDoesNotSlideAndPendingOnlyDeduplicates() async throws {
        let clock = BatchClock()
        let sent = expectation(description: "executor")
        let completed = expectation(description: "completed")
        completed.expectedFulfillmentCount = 3
        var calls = [[String]]()
        let batcher = PendingChooseBatcher<String, String>(schedule: clock.schedule) { work in
            calls.append(work.map(\.input))
            sent.fulfill()
            return work.map(\.input)
        }
        var results = [String]()
        batcher.enqueue(id: UUID(), input: "a", key: "a", group: "g", presentation: false) { if case .success(let v) = $0 { results.append(v); completed.fulfill() } }
        clock.advance(9)
        XCTAssertTrue(calls.isEmpty)
        batcher.enqueue(id: UUID(), input: "b", key: "b", group: "g", presentation: false) { if case .success(let v) = $0 { results.append(v); completed.fulfill() } }
        batcher.enqueue(id: UUID(), input: "a", key: "a", group: "g", presentation: false) { if case .success(let v) = $0 { results.append(v); completed.fulfill() } }
        XCTAssertEqual(clock.deadlines, [10])
        clock.advance(1)
        await fulfillment(of: [sent], timeout: 2)
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(calls, [["a", "b"]])
        XCTAssertEqual(results.sorted(), ["a", "a", "b"])
        XCTAssertFalse(batcher.isActive)
    }

    func testClearAndIndividualPresentationInvalidation() {
        let clock = BatchClock()
        let batcher = PendingChooseBatcher<String, String>(schedule: clock.schedule) { $0.map(\.input) }
        var independent = 0
        var removed = 0
        batcher.enqueue(id: UUID(), input: "a", key: "a", group: "g", presentation: false) { _ in independent += 1 }
        batcher.enqueue(id: UUID(), input: "a", key: "a", group: "g", presentation: true) { _ in removed += 1 }
        batcher.invalidatePresentations()
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(independent, 0)
        XCTAssertEqual(batcher.pendingCount, 1)
        batcher.clear()
        XCTAssertEqual(independent, 1)
        XCTAssertEqual(batcher.pendingCount, 0)
        XCTAssertFalse(batcher.isActive)
        XCTAssertTrue(clock.deadlines.isEmpty)
    }
    func testClearDuringFlushPreservesSnapshotAndStartsOneFreshWindow() async throws {
        let clock = BatchClock()
        let started = expectation(description: "first started")
        let firstDone = expectation(description: "first completed")
        let nextDone = expectation(description: "next completed")
        let release = BatchSignal()
        let calls = BatchRecord<[String]>()
        let batcher = PendingChooseBatcher<String, String>(schedule: clock.schedule) { work in
            calls.append(work.map(\.input))
            if work[0].input == "a" { started.fulfill(); await release.wait() }
            return work.map(\.input)
        }
        batcher.enqueue(id: UUID(), input: "a", key: "a", group: "g", presentation: false) { result in
            XCTAssertEqual(try? result.get(), "a"); firstDone.fulfill()
        }
        clock.advance(10)
        await fulfillment(of: [started], timeout: 2)
        var cleared = 0
        batcher.enqueue(id: UUID(), input: "b", key: "b", group: "g", presentation: false) { result in
            if case .failure = result { cleared += 1 }
        }
        batcher.clear()
        XCTAssertEqual(cleared, 1)
        XCTAssertTrue(batcher.isActive)
        batcher.enqueue(id: UUID(), input: "c", key: "c", group: "g", presentation: false) { result in
            XCTAssertEqual(try? result.get(), "c"); nextDone.fulfill()
        }
        XCTAssertTrue(clock.deadlines.isEmpty)
        await release.open()
        await fulfillment(of: [firstDone], timeout: 2)
        XCTAssertEqual(clock.deadlines, [20])
        clock.advance(9)
        XCTAssertEqual(calls.values, [["a"]])
        clock.advance(1)
        await fulfillment(of: [nextDone], timeout: 2)
        XCTAssertEqual(calls.values, [["a"], ["c"]])
        XCTAssertFalse(batcher.isActive)
        XCTAssertTrue(clock.deadlines.isEmpty)
    }

    func testCancelOnlyOneDeduplicatedWaiterBeforeAndAfterDispatch() async {
        for afterDispatch in [false, true] {
            let clock = BatchClock()
            let started = expectation(description: "started")
            let activeDone = expectation(description: "active done")
            let release = BatchSignal()
            let completions = BatchRecord<String>()
            let batcher = PendingChooseBatcher<String, String>(schedule: clock.schedule) { work in
                started.fulfill()
                await release.wait()
                XCTAssertTrue(work[0].isActive())
                return ["ok"]
            }
            let cancelled = UUID()
            batcher.enqueue(id: cancelled, input: "a", key: "a", group: "g", presentation: false) { result in
                if case .failure(let error) = result { XCTAssertTrue(error is CancellationError) }
                else { XCTFail("cancelled caller succeeded") }
                completions.append("cancelled")
            }
            batcher.enqueue(id: UUID(), input: "a", key: "a", group: "g", presentation: false) { result in
                XCTAssertEqual(try? result.get(), "ok")
                completions.append("active"); activeDone.fulfill()
            }
            if afterDispatch {
                clock.advance(10)
                await fulfillment(of: [started], timeout: 2)
                batcher.cancel(cancelled)
            } else {
                batcher.cancel(cancelled)
                clock.advance(10)
                await fulfillment(of: [started], timeout: 2)
            }
            await release.open()
            await fulfillment(of: [activeDone], timeout: 2)
            XCTAssertEqual(completions.values, ["cancelled", "active"])
            XCTAssertFalse(batcher.isActive)
        }
    }

    func testMismatchAndFailureFanOutWithoutAffectingOtherEnvelope() async {
        for throwing in [false, true] {
            let clock = BatchClock()
            let done = expectation(description: "all results")
            done.expectedFulfillmentCount = 3
            let failures = BatchRecord<String>()
            let batcher = PendingChooseBatcher<String, String>(schedule: clock.schedule) { work in
                if work[0].input == "a" {
                    if throwing { throw NetworkError.invalidResponse }
                    return ["too few"]
                }
                return work.map(\.input)
            }
            for value in ["a", "b", "c"] {
                batcher.enqueue(id: UUID(), input: value, key: value, group: value == "c" ? "other" : "g", presentation: false) { result in
                    if value == "c" { XCTAssertEqual(try? result.get(), "c") }
                    else if case .failure(let error) = result {
                        failures.append(value)
                        if !throwing {
                            let mismatch = error as? PendingChooseBatcher<String, String>.CountMismatch
                            XCTAssertEqual(mismatch?.expected, 2)
                            XCTAssertEqual(mismatch?.actual, 1)
                        }
                    } else { XCTFail("failed group returned success") }
                    done.fulfill()
                }
            }
            clock.advance(10)
            await fulfillment(of: [done], timeout: 2)
            XCTAssertEqual(failures.values.sorted(), ["a", "b"])
            XCTAssertFalse(batcher.isActive)
        }
    }

}

final class BatchClock {
    private struct Job { let id: UUID; let at: Int; let run: () -> Void }
    private let lock = NSLock()
    private var jobs = [Job]()
    private var now = 0
    var onSchedule: (() -> Void)?
    var deadlines: [Int] { lock.lock(); defer { lock.unlock() }; return jobs.map(\.at) }
    func schedule(_ run: @escaping () -> Void) -> () -> Void {
        let id = UUID()
        lock.lock()
        jobs.append(Job(id: id, at: now + PendingChooseBatcher<String, String>.windowMilliseconds, run: run))
        lock.unlock()
        onSchedule?()
        return { self.lock.lock(); self.jobs.removeAll { $0.id == id }; self.lock.unlock() }
    }
    func advance(_ ms: Int) {
        lock.lock()
        now += ms
        let ready = jobs.filter { $0.at <= now }
        jobs.removeAll { $0.at <= now }
        lock.unlock()
        ready.forEach { $0.run() }
    }
}

actor BatchSignal {
    private var opened = false
    private var waiters = [CheckedContinuation<Void, Never>]()
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

final class BatchRecord<Value> {
    private let lock = NSLock()
    private var storage = [Value]()
    var values: [Value] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ value: Value) { lock.lock(); storage.append(value); lock.unlock() }
}

/// State barrier, not a delay: the fake clock advances only after every caller
/// has registered. The deadline only bounds a broken registration/continuation.
func awaitChooseWaiters(_ repository: GravityRepository, _ count: Int) async throws {
    let deadline = Date().addingTimeInterval(3)
    while repository.pendingChooseWaiterCount != count {
        guard Date() < deadline else { throw NSError(domain: "ChooseWaiterBarrier", code: count) }
        await Task.yield()
    }
}

func runControlledChoose<T>(_ repository: GravityRepository, _ clock: BatchClock,
                            operation: @escaping () async -> T) async throws -> T {
    let task = Task { await operation() }
    try await awaitChooseWaiters(repository, 1)
    clock.advance(10)
    return await task.value
}
