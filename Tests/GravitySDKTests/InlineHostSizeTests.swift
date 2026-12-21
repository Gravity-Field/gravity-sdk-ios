import XCTest
import SwiftUI
@testable import GravitySDK

@MainActor final class InlineHostSizeTests: XCTestCase {
    private func response(height: Int?, empty: Bool = false) -> [[String: Any]] {
        var variables: [String: Any] = ["elements": [["type": "text", "text": "inline"]]]
        if let height { variables["frameUI"] = ["container": ["style": ["size": ["height": height]]]] }
        let content: [String: Any] = ["contentId": "c", "deliveryMethod": "inline", "contentType": "native", "variables": variables]
        return empty ? [] : [["payload": [["campaignId": "c", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [content]]]]]
    }

    private func page(_ name: String) -> PageContext { PageContext(type: .other, data: [], location: name) }

    private func withPlacement(uikit: Bool, _ body: (RecordingServer, _ update: @escaping (String, CGFloat?) -> Void,
                                                     _ height: @escaping () -> CGFloat, _ loads: @escaping () -> Int) async throws -> Void) async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.proxyUrl = server.url
        var loads = 0
        let host: UIViewController
        let update: (String, CGFloat?) -> Void
        let height: () -> CGFloat
        if uikit {
            host = UIViewController()
            let inline = GravityInlineView(selector: "s")
            inline.onLoaded = { XCTAssertTrue(Thread.isMainThread); loads += 1 }
            inline.translatesAutoresizingMaskIntoConstraints = false
            host.view.addSubview(inline)
            NSLayoutConstraint.activate([inline.topAnchor.constraint(equalTo: host.view.topAnchor),
                inline.leadingAnchor.constraint(equalTo: host.view.leadingAnchor), inline.widthAnchor.constraint(equalToConstant: 320)])
            update = { inline.contentHeight = $1; inline.initialize(pageContext: self.page($0)) }
            height = { inline.layoutIfNeeded(); host.view.layoutIfNeeded(); return inline.bounds.height }
        } else {
            func placement(_ name: String, _ height: CGFloat?) -> GravityInlineSwiftUIView {
                var view = GravityInlineSwiftUIView(selector: "s", pageContext: page(name))
                view.contentHeight = height
                view.onLoaded = { XCTAssertTrue(Thread.isMainThread); loads += 1 }
                return view
            }
            var measured: CGFloat = -1
            func root(_ name: String, _ height: CGFloat?) -> AnyView {
                AnyView(VStack(spacing: 0) {
                    placement(name, height).background(GeometryReader { geometry in
                        Color.clear.onAppear { measured = geometry.size.height }
                            .onChange(of: geometry.size.height) { measured = $0 }
                    })
                    Spacer(minLength: 0)
                })
            }
            let controller = UIHostingController(rootView: AnyView(Color.clear))
            host = controller
            update = { controller.rootView = root($0, $1) }
            height = { measured }
        }
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await body(server, update, height, { loads })
    }

    private func wait(_ message: String, _ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<150 where !condition() { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    func testHostHeightWinsIsReservedWhileLoadingAndCollapsesWithoutContent() async throws {
        for uikit in [true, false] {
            try await withPlacement(uikit: uikit) { server, update, height, loads in
                let name = uikit ? "uikit" : "swiftui"
                server.reset(content: self.response(height: 40))
                server.holdNextResponse()
                update("/first", 130)
                await self.wait("\(name) reserves the height: \(height())") { height() == 130 }
                await self.wait("\(name) requested") { server.recorded.contains { $0.path == "/choose" } }
                XCTAssertEqual(loads(), 0, name)
                server.releaseHeldResponses()
                await self.wait("\(name) loaded") { loads() == 1 }
                await self.wait("\(name) keeps the host height: \(height())") { height() == 130 }

                update("/first", 90)
                await self.wait("\(name) follows a new height: \(height())") { height() == 90 }
                update("/first", nil)
                await self.wait("\(name) returns to the campaign height: \(height())") { height() == 40 }
                XCTAssertEqual(loads(), 1, "\(name): a height change does not reload")

                server.reset(content: self.response(height: 40, empty: true))
                update("/empty", 130)
                await self.wait("\(name) collapses: \(height())") { height() == 0 && !server.recorded.isEmpty }
                XCTAssertEqual(loads(), 1, "\(name): nothing to show")

                server.reset(content: self.response(height: nil))
                update("/no-height", 130)
                await self.wait("\(name) loaded again") { loads() == 2 }
                await self.wait("\(name) sizes content without a campaign height: \(height())") { height() == 130 }
            }
        }
    }

    func testUIKitReservesTheHeightBeforeTheFirstRenderAndWhileDetached() async throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let server = try RecordingServer()
        try await server.start()
        defer { server.stop(); withExtendedLifetime(fixture) {} }
        sdk.proxyUrl = server.url
        server.reset(content: response(height: 40))
        let inline = GravityInlineView(selector: "s")
        var loads = 0
        inline.onLoaded = { loads += 1 }
        inline.contentHeight = 130
        XCTAssertEqual(inline.intrinsicContentSize.height, 130)
        inline.contentHeight = nil
        XCTAssertEqual(inline.intrinsicContentSize.height, 0)
        inline.contentHeight = 130
        inline.initialize(pageContext: page("/first"))
        XCTAssertEqual(inline.systemLayoutSizeFitting(CGSize(width: 320, height: 0)).height, 130)

        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.addSubview(inline)
        await wait("loaded") { loads == 1 }
        inline.removeFromSuperview()
        inline.initialize(pageContext: page("/second"))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(inline.intrinsicContentSize.height, 130, "a reload that waits for the window")
        host.view.addSubview(inline)
        await wait("loaded again") { loads == 2 }
        XCTAssertEqual(inline.intrinsicContentSize.height, 130)
    }
}
