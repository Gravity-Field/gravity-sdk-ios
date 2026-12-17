import XCTest
@testable import GravitySDK

final class InlineListScopedDeliveryTests: XCTestCase {
    private actor Sends {
        private(set) var counts: [String: Int] = [:]
        func hit(_ url: String) -> Int {
            counts[url, default: 0] += 1
            return counts[url]!
        }
    }
    func testNewLoadResendsURLWhileSameLoadAndLegacyCallsDeduplicate() async {
        let sends = Sends()
        let delivery = VisibleImpressionDelivery(send: { _ = await sends.hit($0) })
        let first = UUID(), second = UUID()
        for scope: UUID? in [first, first, second, second, nil, nil] {
            let result = await delivery.deliverReportingFailure(urls: ["visible"], scope: scope)
            XCTAssertTrue(result.delivered)
        }
        let counts = await sends.counts
        XCTAssertEqual(counts["visible"], 3)
    }
    func testPartialFailureRetriesOnlyUnacknowledgedURLsInEachScope() async {
        for scope: UUID? in [nil, UUID()] {
            let sends = Sends()
            let delivery = VisibleImpressionDelivery(send: { url in
                if await sends.hit(url) <= 3 && url == "bad" { throw URLError(.timedOut) }
            }, sleep: { _ in })
            let first = await delivery.deliverReportingFailure(urls: ["good", "bad"], scope: scope)
            let second = await delivery.deliverReportingFailure(urls: ["good", "bad"], scope: scope)
            XCTAssertFalse(first.delivered)
            XCTAssertTrue(second.delivered)
            let counts = await sends.counts
            XCTAssertEqual(counts["good"], 1)
            XCTAssertEqual(counts["bad"], 4)
        }
    }
}
