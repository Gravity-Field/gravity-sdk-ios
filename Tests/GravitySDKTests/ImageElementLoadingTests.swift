import XCTest
import Combine
import SwiftUI
import UIKit
@testable import GravitySDK

@MainActor final class ImageElementLoadingTests: XCTestCase {
    func testImageSpinnerIsCenteredThenDisappearsOnSuccessAndError() async throws {
        for succeeds in [true, false] {
            let gate = DispatchGroup(); gate.enter(); var held = true
            defer { if held { gate.leave() } }
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            let format = UIGraphicsImageRendererFormat(); format.scale = 1
            let png = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20), format: format).pngData { c in
                UIColor.red.setFill(); c.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
            }
            server.setResponseHandler { _ in .init(json: [:], status: succeeds ? 200 : 500,
                rawBody: succeeds ? png : Data("invalid image".utf8), sendAfter: gate) }
            let data = try JSONSerialization.data(withJSONObject: ["type": "image", "src": server.url + "/" + UUID().uuidString,
                "style": ["size": ["width": 280, "height": 160]]])
            let element = try JSONDecoder().decode(Element.self, from: data)
            var frame = CGRect.zero
            let host = UIHostingController(rootView: GravityImage(element: element, onClickCallback: { _ in })
                .background(GeometryReader { geometry in Color.clear.onAppear { frame = geometry.frame(in: .global) }
                    .onChange(of: geometry.frame(in: .global)) { frame = $0 } })
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
            let window = UIWindow(frame: UIScreen.main.bounds); window.rootViewController = host; window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            _ = await server.waitFor(1)
            let showing = await wait { self.spinners(in: host.view).count == 1 }
            XCTAssertTrue(showing, "Pending image uses a system indicator")
            guard let spinner = spinners(in: host.view).first else { return }
            XCTAssertTrue(spinner.isAnimating)
            let holder = try XCTUnwrap(spinner.superview)
            XCTAssertEqual(holder.bounds.width, 36, accuracy: 1)
            XCTAssertEqual(holder.bounds.height, 36, accuracy: 1)
            let rectangle = holder.convert(holder.bounds, to: window)
            XCTAssertEqual(rectangle.midX, frame.midX, accuracy: 1)
            XCTAssertEqual(rectangle.midY, frame.midY, accuracy: 1)
            gate.leave(); held = false
            let stopped = await wait { self.spinners(in: host.view).isEmpty }; XCTAssertTrue(stopped)
            host.view.layoutIfNeeded()
            let red = redPixels(in: host.view)
            if succeeds { XCTAssertGreaterThan(red, 1000, "Decoded image replaces the indicator") }
            else { XCTAssertEqual(red, 0, "An error retains the previous empty placeholder") }
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertEqual(server.recorded.count, 1, "Loading-state redraws do not issue extra image requests")
        }
    }
    func testLegacyImageContentDoesNotGainASpinner() async throws {
        let gate = DispatchGroup(); gate.enter(); var held = true
        defer { if held { gate.leave() } }
        let server = try RecordingServer(); try await server.start(); defer { server.stop() }
        let png = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).pngData { c in
            UIColor.red.setFill(); c.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
        server.setResponseHandler { _ in .init(json: [:], rawBody: png, sendAfter: gate) }
        let host = UIHostingController(rootView: AsyncUIImage(url: URL(string: server.url + "/legacy")!) { image in
            Color(red: 1, green: 0, blue: 0).opacity(image == nil ? 0 : 1)
        }.frame(width: 100, height: 100))
        let window = UIWindow(frame: UIScreen.main.bounds); window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        _ = await server.waitFor(1)
        XCTAssertTrue(spinners(in: host.view).isEmpty); XCTAssertEqual(redPixels(in: host.view), 0)
        gate.leave(); held = false
        let loaded = await wait { self.redPixels(in: host.view) > 100 }; XCTAssertTrue(loaded)
        XCTAssertTrue(spinners(in: host.view).isEmpty)
    }

    func testOldRequestFailureDoesNotStopTheNewRequestsIndicator() async throws {
        let oldGate = DispatchGroup(), newGate = DispatchGroup(); oldGate.enter(); newGate.enter()
        var oldHeld = true, newHeld = true
        defer { if oldHeld { oldGate.leave() }; if newHeld { newGate.leave() } }
        let server = try RecordingServer(); try await server.start(); defer { server.stop() }
        let png = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10)).pngData { c in
            UIColor.red.setFill(); c.fill(CGRect(x: 0, y: 0, width: 10, height: 10))
        }
        server.setResponseHandler { request in
            request.path == "/old" ? .init(json: [:], rawBody: Data("invalid".utf8), sendAfter: oldGate) :
                .init(json: [:], rawBody: png, sendAfter: newGate)
        }
        let loader = UIImageLoader()
        loader.load(url: URL(string: server.url + "/old")!); _ = await server.waitFor(1)
        loader.load(url: URL(string: server.url + "/new")!); _ = await server.waitFor(2)
        let stopped = expectation(description: "An obsolete failure cannot end the latest load")
        stopped.isInverted = true; var releasedNew = false
        let subscription = loader.$isLoading.dropFirst().sink { loading in
            if !loading && !releasedNew { stopped.fulfill() }
        }
        oldGate.leave(); oldHeld = false
        await fulfillment(of: [stopped], timeout: 0.15)
        XCTAssertTrue(loader.isLoading)
        releasedNew = true; newGate.leave(); newHeld = false
        let loaded = await wait { loader.uiImage != nil && !loader.isLoading }; XCTAssertTrue(loaded)
        withExtendedLifetime(subscription) {}
    }

    func testUnsizedLoadingImageMatchesFlutterFullWidthAnd36PointHeight() async throws {
        let gate = DispatchGroup(); gate.enter(); defer { gate.leave() }
        let server = try RecordingServer(); try await server.start(); defer { server.stop() }
        server.setResponseHandler { _ in .init(json: [:], rawBody: Data("error".utf8), sendAfter: gate) }
        let element = try JSONDecoder().decode(Element.self, from: JSONSerialization.data(withJSONObject: [
            "type": "image", "src": server.url + "/unsized", "style": [String: String]()]))
        var frame = CGRect.zero
        let host = UIHostingController(rootView: VStack {
            GravityImage(element: element, onClickCallback: { _ in })
                .background(GeometryReader { geometry in Color.clear.onAppear { frame = geometry.frame(in: .global) }
                    .onChange(of: geometry.frame(in: .global)) { frame = $0 } })
        }.frame(width: 320, alignment: .topLeading)
         .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
        let window = UIWindow(frame: UIScreen.main.bounds); window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        _ = await server.waitFor(1)
        let ready = await wait { frame.height == 36 && self.spinners(in: host.view).count == 1 }
        XCTAssertTrue(ready)
        XCTAssertEqual(frame.width, 320, accuracy: 1)
        XCTAssertEqual(frame.height, 36, accuracy: 1)
    }

    func testUnsizedLoadingImageInSnackbarRowMatchesFlutter36Square() async throws {
        let fixture = TemporarySDKFixture(); fixture.initialize(); defer { withExtendedLifetime(fixture) {} }
        for template in [TemplateSystemName.snackbar1, .snackbar2] {
            let gate = DispatchGroup(); gate.enter(); defer { gate.leave() }
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            server.setResponseHandler { _ in .init(json: [:], rawBody: Data("error".utf8), sendAfter: gate) }
            let variables = try JSONDecoder().decode(Variables.self, from: JSONSerialization.data(withJSONObject: [
                "frameUI": ["container": ["style": [:]]], "elements": [
                    ["type": "image", "src": server.url + "/" + UUID().uuidString, "style": [:]],
                    ["type": "text", "text": "Expanded text"]]]))
            let content = CampaignContent(contentId:"row",templateSystemName:template,deliveryMethod:.snackBar,contentType:"native",step:nil,variables:variables)
            let host = UIHostingController(rootView: GravitySnackbarContent(content:content,campaign:Campaign(),
                impressionSession:ModalImpressionSession(confirm:{true},release:{}), dismissalTimer: SnackbarTimer(),
                onClickCallback:{_ in},onDismiss:{})
                .frame(width:320,height:100)
                .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading))
            let window=UIWindow(frame:UIScreen.main.bounds);window.rootViewController=host;window.makeKeyAndVisible()
            defer { window.isHidden=true;window.rootViewController=nil }
            _=await server.waitFor(1)
            let ready=await wait{self.spinners(in:host.view).count==1};XCTAssertTrue(ready)
            let holder=try XCTUnwrap(spinners(in:host.view).first?.superview)
            XCTAssertEqual(holder.bounds.width,36,accuracy:1)
            XCTAssertEqual(holder.bounds.height,36,accuracy:1)
            let frame=holder.convert(holder.bounds,to:host.view)
            XCTAssertEqual(frame.minX,0,accuracy:1,"Non-flex snackbar image reserves only36pt before expanded text")
        }
    }

    private func wait(_ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(2)
        while !condition(), Date() < end { try? await Task.sleep(nanoseconds: 10_000_000) }
        return condition()
    }
    private func spinners(in view: UIView) -> [UIActivityIndicatorView] {
        (view as? UIActivityIndicatorView).map { [$0] } ?? view.subviews.flatMap { spinners(in: $0) }
    }
    private func redPixels(in view: UIView) -> Int {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let cg = UIGraphicsImageRenderer(size: view.bounds.size, format: format).image { view.layer.render(in: $0.cgContext) }.cgImage!
        let w = cg.width, h = cg.height; var data = [UInt8](repeating: 0, count: w*h*4)
        let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return stride(from: 0, to: data.count, by: 4).filter { data[$0] > 200 && data[$0+1] < 40 && data[$0+2] < 40 }.count
    }
}


extension ImageElementLoadingTests {
    func testRevealWindowKeepsLoadingUntilImageIsShownAndEndsOnFailure() async throws {
        for succeeds in [true, false] {
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            let png = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).pngData { c in
                UIColor.red.setFill(); c.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
            }
            server.setResponseHandler { _ in .init(json: [:], rawBody: succeeds ? png : Data("invalid".utf8)) }
            let loader = UIImageLoader()
            loader.load(url: URL(string: server.url + "/reveal")!, revealWindow: GravityImageRevealWindow(
                animationStart: Date().addingTimeInterval(-1), animationEnd: Date().addingTimeInterval(0.5)))
            XCTAssertTrue(loader.isLoading)
            _ = await server.waitFor(1)
            if succeeds {
                try await Task.sleep(nanoseconds: 100_000_000)
                XCTAssertTrue(loader.isLoading); XCTAssertNil(loader.uiImage)
            }
            let finished = await wait { !loader.isLoading }; XCTAssertTrue(finished)
            XCTAssertEqual(loader.uiImage != nil, succeeds)
        }
    }

    func testCachedPictureNeverShowsIndicatorAndSmallBoxShrinksIt() async throws {
        let server = try RecordingServer(); try await server.start(); defer { server.stop() }
        let png = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).pngData { c in
            UIColor.red.setFill(); c.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
        server.setResponseHandler { _ in .init(json: [:], rawBody: png) }
        let url = URL(string: server.url + "/cached")!
        let loader = UIImageLoader(); loader.load(url: url)
        let cached = await wait { loader.uiImage != nil }; XCTAssertTrue(cached)
        XCTAssertNotNil(UIImageLoader(url: url).uiImage)
        let element = try JSONDecoder().decode(Element.self, from: JSONSerialization.data(withJSONObject: [
            "type": "image", "src": url.absoluteString, "style": ["size": ["width": 20, "height": 12]]]))
        let host = UIHostingController(rootView: GravityImage(element: element, onClickCallback: { _ in }))
        let window = UIWindow(frame: UIScreen.main.bounds); window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<10 {
            XCTAssertTrue(spinners(in: host.view).isEmpty)
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(server.recorded.count, 1)
        let small = UIHostingController(rootView: GravityImageLoadingIndicator().frame(width: 20, height: 12))
        window.rootViewController = small; window.makeKeyAndVisible(); small.view.layoutIfNeeded()
        let ready = await wait { self.spinners(in: small.view).count == 1 }; XCTAssertTrue(ready)
        let spinner = try XCTUnwrap(spinners(in: small.view).first)
        XCTAssertLessThanOrEqual(spinner.frame.width, 12.1)
        XCTAssertLessThanOrEqual(spinner.frame.height, 12.1)
        XCTAssertTrue(try XCTUnwrap(spinner.superview).accessibilityElementsHidden)
    }

    func testUnsizedFailedPictureCollapsesLoadingHeight() async throws {
        let gate = DispatchGroup(); gate.enter(); var held = true
        defer { if held { gate.leave() } }
        let server = try RecordingServer(); try await server.start(); defer { server.stop() }
        server.setResponseHandler { _ in .init(json: [:], rawBody: Data("error".utf8), sendAfter: gate) }
        let element = try JSONDecoder().decode(Element.self, from: JSONSerialization.data(withJSONObject: [
            "type": "image", "src": server.url + "/failure", "style": [:]]))
        var height: CGFloat = -1
        let host = UIHostingController(rootView: VStack {
            GravityImage(element: element, onClickCallback: { _ in })
                .background(GeometryReader { g in Color.clear.onAppear { height = g.size.height }
                    .onChange(of: g.size.height) { height = $0 } })
        }.frame(width: 320).frame(maxHeight: .infinity, alignment: .top))
        let window = UIWindow(frame: UIScreen.main.bounds); window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let loading = await wait { height == 36 }; XCTAssertTrue(loading)
        gate.leave(); held = false
        let collapsed = await wait { height == 0 && self.spinners(in: host.view).isEmpty }; XCTAssertTrue(collapsed)
    }
}


extension ImageElementLoadingTests {
    func testEmptyAndInvalidURLsDoNotReserveLoadingHeight() throws {
        for src in ["", "%", "http://", "relative/image.png"] {
            let element = try JSONDecoder().decode(Element.self, from: JSONSerialization.data(withJSONObject: [
                "type": "image", "src": src, "style": [:]]))
            let host = UIHostingController(rootView: VStack {
                GravityImage(element: element, onClickCallback: { _ in })
            }.fixedSize(horizontal: false, vertical: true))
            XCTAssertEqual(host.sizeThatFits(in: CGSize(width: 320, height: 800)).height, 0)
            XCTAssertTrue(spinners(in: host.view).isEmpty)
        }
    }
}
