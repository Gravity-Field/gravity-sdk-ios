import XCTest
@testable import GravitySDK

final class EngagementRetryPolicyTests: XCTestCase {
    func testTransientNetworkAndServerFailuresUseOneTwoFourSeconds() async {
        let failures: [Error] = [URLError(.timedOut), URLError(.networkConnectionLost), URLError(.notConnectedToInternet),
            NetworkError.transportError(code: URLError.Code.cannotConnectToHost.rawValue, method: "GET", url: "local"),
            NetworkError.httpError(statusCode: 408), NetworkError.httpError(statusCode: 429),
            NetworkError.httpError(statusCode: 500), NetworkError.httpError(statusCode: 503), NetworkError.httpError(statusCode: 599)]
        for failure in failures {
            let clock = EngagementRetryClock()
            var attempts = 0
            do {
                try await clock.retry.run { attempts += 1; throw failure }
                XCTFail("Exhausted delivery must fail")
            } catch {}
            XCTAssertEqual(attempts, 4, String(describing: failure))
            XCTAssertEqual(clock.delays, [1_000_000_000, 2_000_000_000, 4_000_000_000])
        }
    }

    func testPermanentErrorsInvalidURLAndCancellationNeverRetry() async {
        let failures: [Error] = [NetworkError.httpError(statusCode: 300), NetworkError.httpError(statusCode: 400),
            NetworkError.httpError(statusCode: 401), NetworkError.httpError(statusCode: 404), NetworkError.httpError(statusCode: 499),
            NetworkError.invalidURL("invalid"), NetworkError.invalidResponse, URLError(.badURL),
            URLError(.serverCertificateUntrusted), URLError(.cancelled), CancellationError()]
        for failure in failures {
            let clock = EngagementRetryClock()
            var attempts = 0
            do { try await clock.retry.run { attempts += 1; throw failure }; XCTFail("Must fail") } catch {}
            XCTAssertEqual(attempts, 1)
            XCTAssertTrue(clock.delays.isEmpty)
        }
    }

    func testRequestTimeConsumesBudgetAndLateWakeCannotRepeat() async {
        let clock = EngagementRetryClock()
        var attempts = 0
        do {
            try await clock.retry.run {
                attempts += 1
                clock.advance(attempts == 1 ? 6 : 2.1)
                throw URLError(.timedOut)
            }
            XCTFail("Must fail")
        } catch {}
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(clock.delays, [1_000_000_000])
        let late = EngagementRetryClock()
        attempts = 0
        let retry = EngagementRetry(now: { late.now }, sleep: { _ in late.advance(11) })
        do { try await retry.run { attempts += 1; throw URLError(.timedOut) }; XCTFail("Must fail") } catch {}
        XCTAssertEqual(attempts, 1)
    }

    func testSuccessfulURLIsNotRetriedAndSeparateEventsMayReuseIt() async throws {
        let clock = EngagementRetryClock()
        var attempts = 0
        for _ in 0..<2 { try await clock.retry.run { attempts += 1 } }
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(clock.delays.isEmpty)
    }

    func testCancellingDuringPauseStopsWithoutASecondAttempt() async {
        let paused = expectation(description: "asynchronous pause")
        let hits = TestRequestRecorder<Int>()
        let retry = EngagementRetry(sleep: { _ in
            paused.fulfill()
            try await Task.sleep(nanoseconds: 60_000_000_000)
        })
        let task = Task {
            try await retry.run { hits.append(1); throw URLError(.timedOut) }
        }
        await fulfillment(of: [paused], timeout: 1)
        task.cancel()
        do { try await task.value; XCTFail("Cancellation must propagate") }
        catch { XCTAssertTrue(ReportPolicy.isCancellation(error)) }
        XCTAssertEqual(hits.values.count, 1)
    }

    func testServerFailureIsNotHiddenByLaterNetworkFailures() async {
        let clock = EngagementRetryClock()
        var attempts = 0
        do {
            try await clock.retry.run {
                attempts += 1
                if attempts == 1 { throw NetworkError.httpError(statusCode: 503, method: "GET", url: "local") }
                throw URLError(.timedOut)
            }
            XCTFail("Must fail")
        } catch { XCTAssertTrue(NetworkError.diagnosticText(error).contains("503")) }
    }
}

final class EngagementRetryClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 0
    private var pauses: [UInt64] = []
    var now: TimeInterval { lock.lock(); defer { lock.unlock() }; return time }
    var delays: [UInt64] { lock.lock(); defer { lock.unlock() }; return pauses }
    func advance(_ seconds: TimeInterval) { lock.lock(); time += seconds; lock.unlock() }
    private func pause(_ delay: UInt64) {
        lock.lock(); pauses.append(delay); time += Double(delay) / 1_000_000_000; lock.unlock()
    }
    var retry: EngagementRetry {
        EngagementRetry(now: { self.now }, sleep: { delay in
            self.pause(delay)
        })
    }
}
