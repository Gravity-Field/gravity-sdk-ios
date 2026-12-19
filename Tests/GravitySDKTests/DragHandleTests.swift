import XCTest
import SwiftUI
@testable import GravitySDK

final class DragHandleTests: XCTestCase {
    private func frame(_ handle: String) throws -> FrameUI {
        try JSONDecoder().decode(FrameUI.self, from: Data("{\"container\":{},\"dragHandle\":\(handle)}".utf8))
    }

    func testMalformedOrInvisibleHandleNeverDropsFrame() throws {
        for json in ["null", "7", "true", "[]", "{}", #"{"style":null}"#, #"{"style":{}}"#,
                     #"{"style":{"visible":false}}"#, #"{"style":{"visible":"true"}}"#] {
            XCTAssertNil(try frame(json).dragHandle, json)
        }
    }

    private func assertDefaults(_ json: String) throws {
        let handle = try XCTUnwrap(frame(json).dragHandle)
        XCTAssertEqual(handle.width, 36)
        XCTAssertEqual(handle.height, 4)
        XCTAssertEqual(handle.cornerRadius, 2)
        XCTAssertEqual(handle.color, Color(red: 217/255, green: 217/255, blue: 217/255))
        XCTAssertEqual(handle.margin, GravityMargin(left: 0, right: 0, top: 18, bottom: 4))
    }

    func testVisibleHandleUsesFlutterDefaults() throws {
        try assertDefaults(#"{"style":{"visible":true}}"#)
    }

    func testBrokenStylingUsesDefaults() throws {
        for json in [#"{"style":{"visible":true,"size":"broken","backgroundColor":7,"margin":false,"cornerRadius":[]}}"#,
                     #"{"style":{"visible":true,"size":{"width":-2,"height":0}}}"#] {
            try assertDefaults(json)
        }
    }

    func testFullStyle() throws {
        let handle = try XCTUnwrap(frame(##"{"style":{"visible":true,"size":{"width":"52px","height":6},"cornerRadius":3,"backgroundColor":"#FF0000","margin":{"top":1,"right":2,"bottom":3,"left":4}}}"##).dragHandle)
        XCTAssertEqual(handle.width, 52)
        XCTAssertEqual(handle.height, 6)
        XCTAssertEqual(handle.cornerRadius, 3)
        XCTAssertEqual(handle.color, ParseUtils.parseColor("#FF0000"))
        XCTAssertEqual(handle.margin, GravityMargin(left: 4, right: 2, top: 1, bottom: 3))
    }

    @MainActor func testRenderedHandleHonorsItsOwnDimensionsAndMargins() throws {
        let handle = try XCTUnwrap(frame(#"{"style":{"visible":true}}"#).dragHandle)
        let host = UIHostingController(rootView: GravityDragHandle(handle: handle))
        let size = host.sizeThatFits(in: CGSize(width: 320, height: 200))
        XCTAssertEqual(size.width, 36, accuracy: 0.5)
        XCTAssertEqual(size.height, 26, accuracy: 0.5)
    }

    func testInvalidDimensionsAndMarginsAreSafe() throws {
        for value in ["-2", "0", "\"NaNpx\"", "\"1e999px\""] {
            let handle = try XCTUnwrap(frame("{\"style\":{\"visible\":true,\"size\":{\"width\":\(value),\"height\":\(value)}}}").dragHandle)
            XCTAssertEqual(handle.width, 36)
            XCTAssertEqual(handle.height, 4)
        }
    }

    func testNegativeAndNonFiniteMarginsBecomeZero() {
        let handle = DragHandle(style: Style(margin: GravityMargin(left: -.infinity, right: .nan, top: -18, bottom: -4)))
        XCTAssertEqual(handle.margin, GravityMargin())
    }

    func testContainerAndCloseDecodingRetainsExistingContract() throws {
        struct ExistingFrame: Decodable { let container: Container; let close: Close? }
        for json in ["{}", #"{"container":null}"#, #"{"container":7}"#,
                     #"{"container":{}}"#, #"{"container":{},"close":null}"#,
                     #"{"container":{},"close":{}}"#, #"{"container":{},"close":7}"#,
                     #"{"container":{},"close":{"style":7}}"#] {
            let data = Data(json.utf8)
            XCTAssertEqual((try? JSONDecoder().decode(ExistingFrame.self, from: data)) != nil,
                           (try? JSONDecoder().decode(FrameUI.self, from: data)) != nil, json)
        }
        XCTAssertNil(try JSONDecoder().decode(FrameUI.self, from: Data(#"{"container":{}}"#.utf8)).dragHandle)
        XCTAssertNil(FrameUI(container: Container()).dragHandle)
    }

    func testHeightAndVerticalMarginsAreCappedAt64() throws {
        let handle = try XCTUnwrap(frame(#"{"style":{"visible":true,"size":{"width":60,"height":1000},"margin":{"top":100000,"bottom":1000}}}"#).dragHandle)
        XCTAssertEqual(handle.height, 64)
        XCTAssertEqual(handle.width, 60)
        XCTAssertEqual(handle.cornerRadius, 32)
        XCTAssertEqual(handle.margin.top, 64)
        XCTAssertEqual(handle.margin.bottom, 64)
    }
}
