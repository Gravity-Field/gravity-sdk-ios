import XCTest
@testable import GravitySDK

final class EventQueuePauseTests: XCTestCase {
    private let clocks = TestClocks()

    private func pause(jitter: Double = 0.5) -> EventQueuePause {
        let clocks = clocks
        return EventQueuePause(clock: { clocks.mono }, jitter: { jitter })
    }

    /// Starts each pause after the previous one has ended and returns how long each one was.
    private func ladder(_ times: Int, _ start: (inout EventQueuePause) -> Void) -> [TimeInterval] {
        var value = pause()
        var lengths: [TimeInterval] = []
        for _ in 0..<times {
            start(&value)
            let left = value.remaining()
            lengths.append(left)
            clocks.mono += left
            XCTAssertNil(value.kind(), "the pause ends exactly at its deadline")
        }
        return lengths
    }

    func testNetworkLadder() {
        XCTAssertEqual(ladder(7) { $0.network() }, [5, 15, 45, 120, 300, 900, 900])
    }

    func testServerLadderCapped() {
        XCTAssertEqual(ladder(8) { $0.server() }, [5, 15, 45, 120, 300, 900, 1800, 1800])
    }

    func testConfigurationLadder() {
        XCTAssertEqual(ladder(7) { $0.configuration() }, [60, 120, 300, 900, 1800, 3600, 3600])
    }

    func testJitterBounds() {
        var low = pause(jitter: 0)
        low.network()
        XCTAssertEqual(low.remaining(), 4.0, accuracy: 0.0001)
        var high = pause(jitter: 1)
        high.network()
        XCTAssertEqual(high.remaining(), 6.0, accuracy: 0.0001)
    }

    func testNetworkLadderHasNoCap() {
        var value = EventQueuePause(clock: { [clocks] in clocks.mono }, jitter: { 1 })
        for _ in 0..<5 { value.network(); clocks.mono += value.remaining() }
        value.network()
        XCTAssertEqual(value.remaining(), 1080, accuracy: 0.0001, "900 s + 20 %: the network ladder is not capped")
    }

    func testNetworkRecoveredEndsOnlyNetworkPause() {
        var value = pause()
        value.server()
        value.networkRecovered()
        XCTAssertEqual(value.kind(), .server)
        var network = pause()
        network.network()
        network.networkRecovered()
        XCTAssertNil(network.kind())
    }

    func testNetworkRecoveredRestartsNetworkLadder() {
        var value = pause()
        value.network(); clocks.mono += value.remaining()
        value.network(); clocks.mono += value.remaining()
        value.networkRecovered()
        value.network()
        XCTAssertEqual(value.remaining(), 5, accuracy: 0.0001)
    }

    func testServerAnswerReplacesNetworkPause() {
        var value = pause()
        for _ in 0..<5 { value.network(); clocks.mono += value.remaining() }
        value.network() // 900 s
        value.server()
        XCTAssertEqual(value.kind(), .server)
        XCTAssertEqual(value.remaining(), 5, accuracy: 0.0001, "a server answer replaces even a longer network pause")
    }

    func testLongerPauseIsNotCutShort() {
        var value = pause()
        value.retryAfter(600)
        value.server()
        XCTAssertEqual(value.kind(), .retryAfter)
        XCTAssertEqual(value.remaining(), 600, accuracy: 0.0001)
        var server = pause()
        server.server()
        server.network()
        XCTAssertEqual(server.kind(), .server, "a network failure does not replace a server pause")
    }

    func testSameKindKeepsStepAndEnd() {
        var value = pause()
        value.server()
        clocks.mono += 3
        value.server()
        XCTAssertEqual(value.remaining(), 2, accuracy: 0.0001, "a running pause keeps its end")
        clocks.mono += 2
        value.server()
        XCTAssertEqual(value.remaining(), 15, accuracy: 0.0001, "and the ladder moved one step only")
    }

    func testFlushLiftsAllButRetryAfter() {
        var value = pause()
        value.server()
        XCTAssertTrue(value.liftForFlush())
        XCTAssertNil(value.kind())
        value.server()
        XCTAssertEqual(value.remaining(), 15, accuracy: 0.0001, "flush keeps the ladder's step")
        var retry = pause()
        retry.retryAfter(60)
        XCTAssertFalse(retry.liftForFlush())
        XCTAssertEqual(retry.kind(), .retryAfter)
    }

    func testClearLiftsOnlyNetworkAndConfiguration() {
        var value = pause()
        value.configuration()
        value.liftClientPauses()
        XCTAssertNil(value.kind())
        value.server()
        value.liftClientPauses()
        XCTAssertEqual(value.kind(), .server)
    }

    func testDeliveredRestartsLadders() {
        var value = pause()
        for _ in 0..<3 { value.server(); clocks.mono += value.remaining() }
        value.delivered()
        value.server()
        XCTAssertEqual(value.remaining(), 5, accuracy: 0.0001)
    }

    func testRemainingIsCappedAfterClockMovedBack() {
        var value = pause()
        value.server()
        clocks.mono -= 10_000
        XCTAssertEqual(value.remaining(), EventQueuePause.serverCap, accuracy: 0.0001)
        var network = pause()
        network.network()
        clocks.mono -= 10_000
        XCTAssertEqual(network.remaining(), 3600, accuracy: 0.0001)
    }

    func testRetryAfterOnlyGetsLonger() {
        var value = pause()
        value.retryAfter(60)
        value.retryAfter(10)
        XCTAssertEqual(value.remaining(), 60, accuracy: 0.0001)
        value.retryAfter(120)
        XCTAssertEqual(value.remaining(), 120, accuracy: 0.0001)
    }

    func testConfigurationChangedEndsNetworkAndConfigurationOnly() {
        var value = pause()
        value.configuration()
        value.configurationChanged()
        XCTAssertNil(value.kind())
        value.server()
        value.configurationChanged()
        XCTAssertEqual(value.kind(), .server)
    }

    func testOverloadDuringConfigurationPauseKeepsDeadlineAndLadders() {
        var value = pause()
        value.configuration()
        clocks.advance(1)
        value.server(overload: true)
        XCTAssertEqual(value.kind(), .configuration)
        XCTAssertEqual(value.remaining(), 59, accuracy: 0.0001)
        XCTAssertFalse(value.endsOnEventDelivery(sentAt: clocks.mono + 1))
        value.delivered()
        XCTAssertEqual(value.kind(), .configuration, "even a queued delivery cannot end the overload pause")
        XCTAssertEqual(value.remaining(), 59, accuracy: 0.0001)
        clocks.advance(59)
        var server = value
        value.configuration()
        XCTAssertEqual(value.remaining(), 120, accuracy: 0.0001, "delivery did not reset the configuration step")
        server.server()
        XCTAssertEqual(server.remaining(), 5, accuracy: 0.0001, "the masked overload never advanced the server step")
        XCTAssertTrue(value.endsOnEventDelivery(sentAt: clocks.mono + 1), "the next pause does not inherit the overload flag")
        XCTAssertTrue(server.endsOnEventDelivery(sentAt: clocks.mono + 1))
    }

    func testOverloadConfigurationPauseCanBeFlushedChangedOrCleared() {
        for operation in ["flush", "change", "clear"] {
            var value = pause()
            value.configuration()
            value.server(overload: true)
            XCTAssertFalse(value.endsOnEventDelivery(sentAt: clocks.mono + 1))
            switch operation {
            case "change": value.configurationChanged()
            case "clear": value.liftClientPauses()
            default: XCTAssertTrue(value.liftForFlush())
            }
            XCTAssertNil(value.kind())
            value.configuration()
            XCTAssertEqual(value.remaining(), operation == "clear" ? 60 : 120, accuracy: 0.0001)
            XCTAssertTrue(value.endsOnEventDelivery(sentAt: clocks.mono + 1))
            value.delivered()
            XCTAssertNil(value.kind())
        }
        var server = pause()
        server.server(overload: true)
        server.liftClientPauses()
        XCTAssertEqual(server.kind(), .server)
        XCTAssertFalse(server.endsOnEventDelivery(sentAt: clocks.mono + 1), "clear keeps a server overload pause")
    }
}
