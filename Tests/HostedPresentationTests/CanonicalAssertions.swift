#if CANONICAL_HOSTED
  import Foundation

  // The same interpreter runs in a foreground application, where UIKit can finish
  // real modal transitions. These assertions feed the existing hosted result log.
  class XCTestCase {}
  extension Bundle { static var module: Bundle { .main } }
  struct CanonicalUnwrapError: Error {}
  // swift-format-ignore: AlwaysUseLowerCamelCase
  func XCTFail(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    MainActor.assumeIsolated { HostedPresentationTests.check(false, "\(file):\(line) \(message)") }
  }
  // swift-format-ignore: AlwaysUseLowerCamelCase
  func XCTAssertTrue(
    _ value: @autoclosure () -> Bool, _ message: String = "", file: StaticString = #filePath,
    line: UInt = #line
  ) {
    if !value() { XCTFail(message, file: file, line: line) }
  }
  // swift-format-ignore: AlwaysUseLowerCamelCase
  func XCTAssertFalse(
    _ value: @autoclosure () -> Bool, _ message: String = "", file: StaticString = #filePath,
    line: UInt = #line
  ) {
    XCTAssertTrue(!value(), message, file: file, line: line)
  }
  // swift-format-ignore: AlwaysUseLowerCamelCase
  func XCTAssertEqual<T: Equatable>(
    _ lhs: @autoclosure () throws -> T, _ rhs: @autoclosure () throws -> T, _ message: String = "",
    file: StaticString = #filePath, line: UInt = #line
  ) rethrows {
    let a = try lhs()
    let b = try rhs()
    if a != b { XCTFail("\(message): actual=\(a), expected=\(b)", file: file, line: line) }
  }
  // swift-format-ignore: AlwaysUseLowerCamelCase
  func XCTAssertEqual(
    _ a: Double, _ b: Double, accuracy: Double, _ message: String = "",
    file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertTrue(
      abs(a - b) <= accuracy, "\(message): actual=\(a), expected=\(b)", file: file, line: line)
  }
  // swift-format-ignore: AlwaysUseLowerCamelCase
  func XCTAssertLessThan<T: Comparable>(_ a: T, _ b: T, _ message: String = "") {
    XCTAssertTrue(a < b, message)
  }
  // swift-format-ignore: AlwaysUseLowerCamelCase
  func XCTAssertGreaterThanOrEqual<T: Comparable>(_ a: T, _ b: T, _ message: String = "") {
    XCTAssertTrue(a >= b, message)
  }
  // swift-format-ignore: AlwaysUseLowerCamelCase
  func XCTAssertNil<T>(_ a: @autoclosure () throws -> T?, _ message: String = "") {
    do {
      let value = try a()
      XCTAssertTrue(value == nil, message)
    } catch { XCTFail("\(message): \(error)") }
  }
  // swift-format-ignore: AlwaysUseLowerCamelCase
  func XCTAssertNotNil<T>(_ a: T?, _ message: String = "") { XCTAssertTrue(a != nil, message) }
  // swift-format-ignore: AlwaysUseLowerCamelCase
  func XCTUnwrap<T>(
    _ a: T?, _ message: String = "", file: StaticString = #filePath, line: UInt = #line
  ) throws -> T {
    guard let a else {
      XCTFail("Unwrap: \(message)", file: file, line: line)
      throw CanonicalUnwrapError()
    }
    return a
  }
#endif
