import XCTest
import SwiftUI
import UIKit
@testable import GravitySDK

@MainActor final class ImageReviewRegressionTests: XCTestCase {
    private func png() -> Data {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 120, height: 60), format: format).pngData { c in
            UIColor.red.setFill(); c.fill(CGRect(x: 0, y: 0, width: 120, height: 60))
        }
    }
    private func element(_ src: String) throws -> Element {
        try JSONDecoder().decode(Element.self, from: JSONSerialization.data(withJSONObject: ["type": "image", "src": src, "style": [:]]))
    }
    private func wait(_ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(2)
        while !condition(), Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
        return condition()
    }
    private func spinners(_ v: UIView) -> Int { (v is UIActivityIndicatorView ? 1 : 0) + v.subviews.reduce(0) { $0 + spinners($1) } }
    func testDataPictureRenders() async throws {
        let image = try element("data:image/png;base64," + png().base64EncodedString())
        let host = UIHostingController(rootView: GravityImage(element: image, onClickCallback: { _ in }))
        let window = UIWindow(frame: UIScreen.main.bounds); window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let rendered = await wait {
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            let cg = UIGraphicsImageRenderer(bounds: host.view.bounds, format: format).image { host.view.layer.render(in: $0.cgContext) }.cgImage!
            var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
            let context = CGContext(data: &bytes, width: cg.width, height: cg.height, bitsPerComponent: 8, bytesPerRow: cg.width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return stride(from: 0, to: bytes.count, by: 4).filter { bytes[$0] > 220 && bytes[$0+1] < 30 && bytes[$0+2] < 30 }.count >= 6900 // The picture has 7200 pixels; edge blending differs between iOS versions.
        }
        XCTAssertTrue(rendered)
    }
    func testAddressWithUnescapedCharactersIsRequestedEncodedOnce() async throws {
        let server = try RecordingServer(); try await server.start(); defer { server.stop() }
        let bytes = png()
        server.setResponseHandler { _ in .init(json: [:], rawBody: bytes) }
        func src(_ name: String) -> String { server.url + "/\(name)%7Cb|c d-имя.png" }
        for (name, view) in [("image", AnyView(GravityImage(element: try element(src("image")), onClickCallback: { _ in }))),
                             ("background", AnyView(GravityBackgroundView(backgroundColor: nil, backgroundImage: src("background"), backgroundFit: nil))),
                             ("web", AnyView(GravityWebview(element: try element(src("web")))))] {
            let expected = "/\(name)%7Cb%7Cc%20d-%D0%B8%D0%BC%D1%8F.png"
            let seen = expectation(description: "requested"); seen.assertForOverFulfill = false
            server.observeRequests { if $0.path == expected { seen.fulfill() } }
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = UIHostingController(rootView: view)
            window.makeKeyAndVisible()
            await fulfillment(of: [seen], timeout: 5)
            window.isHidden = true; window.rootViewController = nil
        }
    }
    func testFailedPictureKeepsStartAlignedTextAtSameEdge() async throws {
        let gate = DispatchGroup(); gate.enter(); var held = true
        defer { if held { gate.leave() } }
        let server = try RecordingServer(); try await server.start(); defer { server.stop() }
        server.setResponseHandler { _ in .init(json: [:], rawBody: Data("failed".utf8), sendAfter: gate) }
        let image = try element(server.url + "/failure")
        var left: CGFloat = -1
        let host = UIHostingController(rootView: VStack(alignment: .leading) {
            Text("Start").background(GeometryReader { g in Color.clear.onAppear { left = g.frame(in: .global).minX }
                .onChange(of: g.frame(in: .global)) { left = $0.minX } })
            GravityImage(element: image, onClickCallback: { _ in })
        }.frame(width: 300))
        let window = UIWindow(frame: UIScreen.main.bounds); window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let loading = await wait { self.spinners(window) == 1 && left >= 0 }; XCTAssertTrue(loading)
        let before = left
        gate.leave(); held = false
        let done = await wait { self.spinners(window) == 0 }; XCTAssertTrue(done)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(left, before, accuracy: 0.5)
    }
    func testSameURLFirstSuccessSurvivesSecondFailure() async throws {
        for successFirst in [false, true] {
            let first = DispatchGroup(), second = DispatchGroup(); first.enter(); second.enter()
            var firstHeld = true, secondHeld = true
            defer { if firstHeld { first.leave() }; if secondHeld { second.leave() } }
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            var count = 0; let bytes = png()
            server.setResponseHandler { _ in
                count += 1
                return .init(json: [:], rawBody: count == 1 ? bytes : Data("failed".utf8), sendAfter: count == 1 ? first : second)
            }
            let loader = UIImageLoader(); let url = URL(string: server.url + "/same")!
            loader.load(url: url); _ = await server.waitFor(1)
            loader.load(url: url); _ = await server.waitFor(2)
            if successFirst {
                first.leave(); firstHeld = false
                let shown = await wait { loader.uiImage != nil }; XCTAssertTrue(shown)
                second.leave(); secondHeld = false
            } else {
                second.leave(); secondHeld = false
                let failed = await wait { !loader.isLoading }; XCTAssertTrue(failed)
                first.leave(); firstHeld = false
            }
            let shown = await wait { loader.uiImage != nil && !loader.isLoading }; XCTAssertTrue(shown)
        }
    }
    func testTooltipHeightTracksImageSuccessAndFailure() async throws {
        let fixture = TemporarySDKFixture(); let sdk = fixture.initialize()
        for succeeds in [true, false] {
            let gate = DispatchGroup(); gate.enter(); var held = true
            defer { if held { gate.leave() } }
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            let bytes = png()
            server.setResponseHandler { _ in .init(json: [:], rawBody: succeeds ? bytes : Data("failed".utf8), sendAfter: gate) }
            let variables = try JSONDecoder().decode(Variables.self, from: JSONSerialization.data(withJSONObject: [
                "frameUI": ["container": ["style": ["padding": ["left": 16, "right": 16, "top": 16, "bottom": 16]]]],
                "positioning": ["direction": "bottom"], "elements": [["type": "text", "text": "Hi there", "style": ["fontSize": 20]],
                    ["type": "image", "src": server.url + "/image", "style": [:]]]]))
            let content = CampaignContent(contentId: "review-tooltip", deliveryMethod: .tooltip, contentType: "native", step: nil, variables: variables)
            let window = UIWindow(frame: UIScreen.main.bounds); let host = UIViewController(); window.rootViewController = host; window.makeKeyAndVisible()
            let selector = UUID().uuidString
            let anchor = GravityAnchorView(selector: selector); anchor.frame = CGRect(x: 160, y: 170, width: 60, height: 30); host.view.addSubview(anchor)
            let tooltip = GravityTooltipPresentation(sdk: sdk, host: host, anchor: try XCTUnwrap(GravityAnchorRegistry.registration(selector: selector)),
                content: content, campaign: Campaign(), pageContext: PageContext(type: .other, data: [], location: "/review"),
                valid: { true }, visibleFrame: { _, _ in false }, announce: { _, _, _ in }, didRemove: { _ in })
            defer { tooltip.invalidate(); anchor.removeFromSuperview(); window.isHidden = true; window.rootViewController = nil }
            XCTAssertTrue(tooltip.attach())
            let loading = await wait { self.spinners(window) == 1 }; XCTAssertTrue(loading)
            try await Task.sleep(nanoseconds: 100_000_000)
            let before = try XCTUnwrap(tooltip.outerRect).height
            gate.leave(); held = false
            let resized = await wait {
                guard self.spinners(window) == 0, let height = tooltip.outerRect?.height else { return false }
                return succeeds ? height > before + 15 : height < before - 15
            }
            XCTAssertTrue(resized, "success=\(succeeds), before=\(before), after=\(tooltip.outerRect?.height ?? -1)")
        }
    }
}
