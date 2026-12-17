import XCTest
import SwiftUI
import UIKit
@testable import GravitySDK

@MainActor final class InlineRootContentTests: XCTestCase {
    private enum Placement: CaseIterable { case uikit, swiftui, list }
    private let page = PageContext(type: .other, data: [], location: "/inline-root")

    private func content(_ id: String, step: Int? = nil, height: Int = 100) -> [String: Any] {
        var result: [String: Any] = ["contentId": id, "contentType": "native", "deliveryMethod": step == nil ? "inline" : "bottom_sheet",
            "variables": ["frameUI": ["container": ["style": ["size": ["width": 200, "height": height], "backgroundColor": step == nil ? "#00FF00" : "#FF0000"]]],
                "elements": [["type": "text", "text": id]]]]
        if let step { result["step"] = step }
        return result
    }

    private func answer(_ contents: [[String: Any]], base: String) -> [[String: Any]] {
        let contents = contents.map { content in
            var content = content
            if var variables = content["variables"] as? [String: Any], let id = content["contentId"] as? String {
                variables["onImpression"] = ["action": "impression"]
                variables["onVisibleImpression"] = ["action": "visible_impression"]
                content["variables"] = variables
                content["events"] = [["type": "impression", "urls": [base + "/i/" + id]],
                    ["type": "visible_impression", "urls": [base + "/v/" + id]]]
            }
            return content
        }
        return [["payload": [["campaignId": "campaign", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": contents]]]]
    }

    @MainActor private final class Mounted {
        let window = UIWindow(frame: UIScreen.main.bounds)
        let view: UIView
        let refresh: () -> Void
        let fittingHeight: (() -> CGFloat)?
        init(host: UIViewController, view: UIView, fittingHeight: (() -> CGFloat)? = nil, refresh: @escaping () -> Void) {
            self.view = view; self.refresh = refresh; self.fittingHeight = fittingHeight
            window.rootViewController = host; window.makeKeyAndVisible()
        }
        func remount() {
            let host = window.rootViewController
            window.rootViewController = nil; window.rootViewController = host; window.makeKeyAndVisible()
        }
        func close() { window.isHidden = true; window.rootViewController = nil }
    }

    private func mount(_ placement: Placement) -> Mounted {
        if placement == .swiftui {
            let host = UIHostingController(rootView: GravityInlineSwiftUIView(selector: "root", pageContext: page))
            return Mounted(host: host, view: host.view, fittingHeight: {
                host.sizeThatFits(in: CGSize(width: 200, height: 800)).height - host.view.safeAreaInsets.top - host.view.safeAreaInsets.bottom
            }, refresh: {
                host.rootView = GravityInlineSwiftUIView(selector: "root", pageContext: self.page)
            })
        }
        let host = UIViewController()
        let view: UIView
        let refresh: () -> Void
        if placement == .uikit {
            let inline = GravityInlineView(selector: "root")
            refresh = { inline.initialize(pageContext: self.page) }; refresh(); view = inline
        } else {
            let inline = GravityInlineListView(groupSelector: "root")
            refresh = { inline.initialize(pageContext: self.page) }; refresh(); view = inline
        }
        host.view.addSubview(view); view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([view.topAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.topAnchor, constant: 20),
            view.leadingAnchor.constraint(equalTo: host.view.leadingAnchor, constant: 20), view.widthAnchor.constraint(equalToConstant: 200)])
        return Mounted(host: host, view: view, refresh: refresh)
    }

    private func hasRootBackground(_ view: UIView) -> Bool {
        view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { context in
            view.layer.render(in: context.cgContext)
        }
        guard let image = image.cgImage else { return false }
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let hasGreen = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return stride(from: 0, to: buffer.count, by: 4).contains { offset in
                buffer[offset] < 30 && buffer[offset + 1] > 220 && buffer[offset + 2] < 30
            }
        }
        return hasGreen
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testEveryPlacementKeepsFirstRootForRenderingHeightAndImpressionsAfterRemount() async throws {
        try await assertRootSelection(acrossVariations: false)
    }

    func testEveryPlacementFindsFirstRootAfterStepOnlyVariation() async throws {
        try await assertRootSelection(acrossVariations: true)
    }

    private func assertRootSelection(acrossVariations: Bool) async throws {
        for placement in Placement.allCases {
            let fixture = TemporarySDKFixture()
            var impressions: [String] = [], visible: [String] = []
            let sdk = fixture.initialize { event in
                if let event = event as? ContentImpressionEvent { impressions.append(event.content.contentId) }
                if let event = event as? ContentVisibleImpressionEvent { visible.append(event.content.contentId) }
            }
            sdk.setUser(userId: "root-user", sessionId: "root-session")
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            var campaigns = answer([content("step-one", step: 1, height: 310), content("step-zero", step: 0, height: 320),
                ["contentId": "malformed"], content("first-root"), content("second-root", height: 220)], base: server.url)
            if acrossVariations {
                let variation = (campaigns[0]["payload"] as! [[String: Any]])[0]
                let contents = variation["contents"] as! [[String: Any]]
                var steps = variation, roots = variation
                steps["contents"] = Array(contents.prefix(2))
                roots["contents"] = Array(contents.dropFirst(2))
                roots["variationId"] = "later"
                campaigns[0]["payload"] = [steps, roots]
            }
            server.reset(content: campaigns)
            let mounted = mount(placement); defer { mounted.close(); withExtendedLifetime(fixture) {} }
            await wait { !impressions.isEmpty && !visible.isEmpty }
            XCTAssertEqual(impressions, ["first-root"], "\(placement)")
            XCTAssertEqual(visible, ["first-root"], "\(placement)")
            XCTAssertEqual(mounted.fittingHeight?() ?? mounted.view.intrinsicContentSize.height, 100, accuracy: 0.5, "\(placement)")
            if placement != .list { await wait { self.hasRootBackground(mounted.view) } }
            mounted.refresh(); mounted.remount()
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 1, "\(placement)")
            XCTAssertEqual(visible, ["first-root"], "Recreated tracker retains root visibility for \(placement)")
            XCTAssertTrue(impressions.allSatisfy { $0 == "first-root" })
            if placement == .list { XCTAssertEqual(impressions.count, 1) }
        }
    }

    func testEveryPlacementTreatsNumberedOnlyCampaignAsEmpty() async throws {
        for placement in Placement.allCases {
            let fixture = TemporarySDKFixture(); var impressions = 0
            let sdk = fixture.initialize { event in
                if event is ContentImpressionEvent || event is ContentVisibleImpressionEvent { impressions += 1 }
            }
            sdk.setUser(userId: "empty-user", sessionId: "empty-session")
            let server = try RecordingServer(); try await server.start(); defer { server.stop() }
            sdk.setOptions(options: nil, contentSettings: nil, proxyUrl: server.url)
            server.reset(content: answer([content("one", step: 1, height: 310), content("zero", step: 0, height: 320)], base: server.url))
            let mounted = mount(placement); defer { mounted.close(); withExtendedLifetime(fixture) {} }
            await wait { server.recorded.contains { $0.path == "/choose" } }
            try await Task.sleep(nanoseconds: 200_000_000)
            XCTAssertEqual(impressions, 0, "\(placement)")
            XCTAssertEqual(mounted.fittingHeight?() ?? mounted.view.intrinsicContentSize.height, 0, accuracy: 0.5, "\(placement)")
        }
    }
}
