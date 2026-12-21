import Foundation
import XCTest
@testable import GravitySDK

/// A wait that a test ends by cancelling it. `UInt64.max` returns at once on some simulators.
let endlessPause: UInt64 = 3_600_000_000_000

/// Wall and monotonic test clocks that always advance together.
final class TestClocks: @unchecked Sendable {
    private let lock = NSLock()
    private var wallValue = Date(timeIntervalSince1970: 1_794_960_000) // 2026-11-18T00:00Z
    private var monoValue: TimeInterval = 1_000

    var wall: Date {
        get { lock.lock(); defer { lock.unlock() }; return wallValue }
        set { lock.lock(); defer { lock.unlock() }; wallValue = newValue }
    }

    var mono: TimeInterval {
        get { lock.lock(); defer { lock.unlock() }; return monoValue }
        set { lock.lock(); defer { lock.unlock() }; monoValue = newValue }
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        wallValue.addTimeInterval(seconds)
        monoValue += seconds
    }
}

/// Answers queue sends from a script, then from `fallback`, recording every entry sent.
actor ScriptedSender {
    private(set) var sent: [OfflineEventQueue.Entry] = []
    private var script: [Result<EventDeliveryResponse, Error>]
    private var fallback: Result<EventDeliveryResponse, Error>

    init(_ script: [Result<EventDeliveryResponse, Error>] = [],
         fallback: Result<EventDeliveryResponse, Error> = .success(.ok())) {
        self.script = script
        self.fallback = fallback
    }

    func push(_ result: Result<EventDeliveryResponse, Error>) { script.append(result) }

    /// Replaces the answer used once the script is exhausted.
    func setFallback(_ result: Result<EventDeliveryResponse, Error>) { fallback = result }

    func send(_ entry: OfflineEventQueue.Entry) throws -> EventDeliveryResponse {
        sent.append(entry)
        let result = script.isEmpty ? fallback : script.removeFirst()
        return try result.get()
    }

    var count: Int { sent.count }
    var bodies: [Data] { sent.map(\.body) }
}

extension EventDeliveryResponse {
    static func ok(_ body: String = #"{"campaigns":[]}"#) -> EventDeliveryResponse {
        EventDeliveryResponse(status: 200, body: Data(body.utf8), contentType: "application/json")
    }

    static func status(_ code: Int, retryAfter: String? = nil, body: String = "") -> EventDeliveryResponse {
        EventDeliveryResponse(status: code, body: Data(body.utf8), retryAfter: [retryAfter].compactMap { $0 })
    }
}

func eventBody(_ name: String = "e") -> Data {
    Data(#"{"sec":"s","device":{},"data":[{"name":"\#(name)"}],"user":{"uid":"u1","ses":"s1"},"ctx":{},"options":{}}"#.utf8)
}

/// Collects the queue's reports in order.
final class QueueReportSink: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [QueueReport] = []
    var add: @Sendable (QueueReport) -> Void {
        { [self] report in lock.lock(); stored.append(report); lock.unlock() }
    }
    var reports: [QueueReport] { lock.lock(); defer { lock.unlock() }; return stored }
}

/// Polls `condition` (a timer task or a scheduled wake-up runs on its own) for up to 5 s.
func eventually(_ message: String = "condition never held", file: StaticString = #filePath, line: UInt = #line,
                _ condition: () async -> Bool) async {
    let deadline = Date().addingTimeInterval(5)
    while !(await condition()) {
        guard Date() < deadline else { XCTFail(message, file: file, line: line); return }
        await Task.yield()
    }
}
