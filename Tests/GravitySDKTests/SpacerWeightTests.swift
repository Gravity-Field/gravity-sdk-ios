import XCTest
import SwiftUI
@testable import GravitySDK

@MainActor final class SpacerWeightTests: ProductsGridTestCase {
    private func block(_ height: Int = 20) -> String {
        ##"{"type":"button","text":"","onClick":{"action":"close"},"style":{"backgroundColor":"#FF0000","cornerRadius":0,"size":{"width":60,"height":\##(height)}}}"##
    }

    private func spacer(_ weight: String?) -> String {
        weight.map { #"{"type":"spacer","style":{"weight":\#($0)}}"# } ?? #"{"type":"spacer"}"#
    }

    private func elements(_ json: [String]) throws -> [Element] {
        try JSONDecoder().decode([Element].self, from: Data("[\(json.joined(separator: ","))]".utf8))
    }

    /// Top edges of the red blocks in a 100 x 300 stack without its own gaps.
    private func tops(_ json: [String], inCard: Bool) throws -> [CGFloat] {
        let elements = try elements(json)
        let item = try JSONDecoder().decode(Item.self, from: Data(#"{"id":"1"}"#.utf8))
        let content = CampaignContent(contentId: "spacer", deliveryMethod: .fullScreen, contentType: "test", step: nil,
                                      variables: Variables(elements: elements))
        let root = VStack(spacing: 0) {
            if inCard {
                GravityElementsInCard(elements: elements, onClickCallback: { _ in }, item: item)
            } else {
                GravityElements(content: content, campaign: Campaign(), onClickCallback: { _ in })
            }
        }
        .frame(width: 100, height: 300, alignment: .top)
        .background(Color.white)
        .edgesIgnoringSafeArea(.all)
        let host = UIHostingController(rootView: root)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 300))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        settle(host)
        return redRuns(in: host.view)
    }

    private func redRuns(in view: UIView) -> [CGFloat] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: view.bounds.size, format: format).image {
            view.layer.render(in: $0.cgContext)
        }
        let width = Int(view.bounds.width), height = Int(view.bounds.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image.cgImage!, in: CGRect(x: 0, y: 0, width: width, height: height))
        let isRed = (0..<height).map { y -> Bool in
            let i = (y * width + width / 2) * 4
            return pixels[i] > 200 && pixels[i + 1] < 90 && pixels[i + 2] < 90
        }
        return isRed.indices.filter { isRed[$0] && ($0 == 0 || !isRed[$0 - 1]) }.map { CGFloat($0) }
    }

    private func check(_ json: [String], _ expected: [CGFloat], file: StaticString = #filePath, line: UInt = #line) throws {
        for inCard in [false, true] {
            let actual = try tops(json, inCard: inCard)
            XCTAssertEqual(actual.count, expected.count, "inCard \(inCard): \(actual)", file: file, line: line)
            for (a, e) in zip(actual, expected) {
                XCTAssertEqual(a, e, accuracy: 1.5, "inCard \(inCard): \(actual)", file: file, line: line)
            }
        }
    }

    // Three blocks of 20 leave 240 of 300.
    func testFreeHeightIsSharedByWeight() throws {
        try check([block(), spacer("1"), block(), spacer("3"), block()], [0, 80, 280])
        try check([block(), spacer(nil), block(), spacer("2"), block()], [0, 100, 280])
    }

    func testEqualWeightsKeepEqualShares() throws {
        try check([block(), spacer(nil), block(), spacer(nil), block()], [0, 140, 280])
        try check([block(), spacer("5"), block(), spacer("5"), block()], [0, 140, 280])
        try check([block(), spacer("7"), block()], [0, 280])
    }

    func testSpacerWithoutPositiveWeightTakesNoHeight() throws {
        for weight in ["0", "-1"] {
            try check([block(), spacer(weight), block(30), spacer("1"), block()], [0, 280])
        }
    }

    func testElementsThatDrawNothingAddNoGap() throws {
        func height(_ json: [String], inCard: Bool) throws -> CGFloat {
            let elements = try elements(json)
            let item = try JSONDecoder().decode(Item.self, from: Data(#"{"id":"1"}"#.utf8))
            let content = CampaignContent(contentId: "gap", deliveryMethod: .modal, contentType: "test", step: nil,
                                          variables: Variables(elements: elements))
            return UIHostingController(rootView: VStack {
                if inCard {
                    GravityElementsInCard(elements: elements, onClickCallback: { _ in }, item: item)
                } else {
                    GravityElements(content: content, campaign: Campaign(), onClickCallback: { _ in })
                }
            }.fixedSize()).sizeThatFits(in: CGSize(width: 320, height: 600)).height
        }
        for inCard in [false, true] {
            let expected = try height([block(), block()], inCard: inCard)
            for hidden in [spacer("0"), #"{"type":"items-container"}"#, #"{"type":"new-type"}"#] {
                XCTAssertEqual(try height([block(), hidden, block()], inCard: inCard), expected, accuracy: 0.5, hidden)
            }
        }
    }

    func testSpacerKeepsTheDefaultGapsOfTheStack() throws {
        let block = try XCTUnwrap(elements([block()]).first)
        func height(_ weight: String?) throws -> CGFloat {
            let content = CampaignContent(contentId: "gap", deliveryMethod: .modal, contentType: "test", step: nil,
                                          variables: Variables(elements: [block] + (try elements([spacer(weight)])) + [block]))
            return UIHostingController(rootView: VStack {
                GravityElements(content: content, campaign: Campaign(), onClickCallback: { _ in })
            }.fixedSize()).sizeThatFits(in: CGSize(width: 320, height: 600)).height
        }
        func reference<V: View>(_ spacer: V) -> CGFloat {
            UIHostingController(rootView: VStack {
                GravityButton(element: block, onClickCallback: { _ in })
                spacer
                GravityButton(element: block, onClickCallback: { _ in })
            }.fixedSize()).sizeThatFits(in: CGSize(width: 320, height: 600)).height
        }
        let plain = Spacer().frame(minHeight: 0, maxHeight: .infinity)
        XCTAssertEqual(try height(nil), reference(plain), accuracy: 0.5)
        XCTAssertEqual(try height("1"), reference(plain.frame(maxHeight: .infinity)), accuracy: 0.5)
    }

    func testOffsetsIgnoreInvalidWeightsAndStayFinite() throws {
        let shares = SpacerShares(try elements([spacer("1e38"), block(), spacer("1e38"), spacer("0"), spacer("3e38"), block()]))
        XCTAssertEqual(shares.offset(at: 1, height: 100), -40, accuracy: 0.01)
        XCTAssertEqual(shares.offset(at: 5, height: 100), 0, accuracy: 0.01)
        XCTAssertEqual(shares.offset(at: 5, height: 0), 0)
    }
}
