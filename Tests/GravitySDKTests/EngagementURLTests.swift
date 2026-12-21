import XCTest
@testable import GravitySDK

final class EngagementURLTests: XCTestCase {
    func testUnescapedCharactersAreEncodedOnce() {
        for (value, expected) in [
            ("https://t.test/e/a|b?x={id}&y=a|b", "https://t.test/e/a%7Cb?x=%7Bid%7D&y=a%7Cb"),
            ("https://t.test/e?name=two words&done=%7Cok%20a+b", "https://t.test/e?name=two%20words&done=%7Cok%20a+b"),
            ("https://t.test?name=имя#a b", "https://t.test?name=%D0%B8%D0%BC%D1%8F#a%20b")
        ] {
            XCTAssertNil(EngagementTransport.strictURL(value), value)
            XCTAssertEqual(EngagementTransport.url(value)?.absoluteString, expected)
        }
    }

    func testOtherAddressesAreParsedAsBefore() {
        for value in ["https://t.test/e?a=1&b=%2F%7C&empty=&a=2+3#f", "http://127.0.0.1:80/e;v=1?q=it's", "relative/path", "relative|path",
                      "https://t.test/e?bad=%zz", "https://пример.рф/e", "https://bad host/e", "https://", ""] {
            XCTAssertEqual(EngagementTransport.url(value), URL(string: value), value)
        }
    }
}
