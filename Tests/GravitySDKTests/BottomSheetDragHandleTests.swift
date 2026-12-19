import XCTest
import SwiftUI
@testable import GravitySDK

@MainActor final class BottomSheetDragHandleTests: ProductsGridTestCase {
    private func paintedHandle(in view: UIView) throws -> CGRect? {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: format).image { context in
            view.layer.render(in: context.cgContext)
        }
        let cgImage = try XCTUnwrap(image.cgImage)
        let width = cgImage.width, height = cgImage.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var result = CGRect.null
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                if bytes[offset] == 217 && bytes[offset + 1] == 217 && bytes[offset + 2] == 217 {
                    result = result.union(CGRect(x: x, y: y, width: 1, height: 1))
                }
            }
        }
        return result.isNull ? nil : result
    }

    private func content(count: Int, handle: String?) throws -> CampaignContent {
        let handleField = handle.map { ",\"dragHandle\":\($0)" } ?? ""
        let json = """
        {"contentId":"handle","contentType":"native","deliveryMethod":"bottomSheet",
         "variables":{"frameUI":{"container":{"style":{"backgroundColor":"#FFFFFF"}}\(handleField)},
         "elements":\(count == 0 ? "[]" : "[{\"type\":\"productsContainer\",\"style\":{\"productContainerType\":\"grid\"}}]")},
         "products":{"strategyId":"s","fallback":false,"slots":[
         \((0..<count).map { "{\"item\":{},\"strId\":\($0),\"slotId\":\"\($0)\",\"fallback\":false}" }.joined(separator: ","))]}}
        """
        return try JSONDecoder().decode(CampaignContent.self, from: Data(json.utf8))
    }

    func testHandleOnlySheetIsSkipped() throws {
        let fixture = TemporarySDKFixture(); let sdk = fixture.initialize()
        let content = try content(count: 0, handle: #"{"style":{"visible":true}}"#)
        XCTAssertFalse(content.hasRenderableElements)
        XCTAssertFalse(content.canRenderInApp())
        let host = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { window.isHidden = true; withExtendedLifetime(fixture) {} }
        XCTAssertFalse(sdk.showBackendContent(host, content, Campaign()))
        XCTAssertNil(host.presentedViewController)
    }

    func testHandleSurvivesProductFilterAndPreparation() async throws {
        let fixture = TemporarySDKFixture()
        fixture.initialize(GravitySDK(apiKey: fixture.apiKey, section: fixture.section,
            gravityEventCallback: nil, productViewBuilder: nil, productFilter: { $0.strId == 1 }, uiSettings: nil))
        defer { withExtendedLifetime(fixture) {} }
        let original = try content(count: 3, handle: #"{"style":{"visible":true}}"#)
        XCTAssertEqual(original.products?.slots?.map(\.strId), [1])
        let prepared = await GravitySDK.resolvedContent(original, Campaign(), preparation: InAppPreparation { content, _ in
            content.filteringProducts { _ in true }
        })
        XCTAssertEqual(prepared?.variables?.frameUI?.dragHandle?.height, 4)
        XCTAssertEqual(prepared?.variables?.frameUI?.dragHandle?.width, 36)
    }

    func testHandleAddsSheetHeightAndStaysAboveScrollingContent() async throws {
        for count in [1, 12] {
            var tops: [CGFloat] = []
            for handle in [nil, #"{"style":{"visible":false}}"#, #"{"style":{"visible":true}}"#,
                           #"{"style":{"visible":true,"size":{"height":1000},"margin":{"top":100000}}}"#,
                           #"{"style":{"visible":true,"size":{"width":1e300,"height":1e300},"margin":{"top":1e300,"bottom":1e300}}}"#] as [String?] {
                let fixture = TemporarySDKFixture()
                let builder = GridTestBuilder()
                fixture.initialize(GravitySDK(apiKey: fixture.apiKey, section: fixture.section,
                    gravityEventCallback: nil, productViewBuilder: builder, productFilter: nil, uiSettings: nil))
                let content = try content(count: count, handle: handle)
                let host = UIHostingController(rootView: GravityBottomSheetContent(content: content, campaign: Campaign(),
                    impressionSession: ModalImpressionSession(confirm: { true }, release: {}), onBindClose: { _ in },
                    onClickCallback: { _ in }, onDismiss: {}))
                let window = UIWindow(frame: UIScreen.main.bounds)
                window.rootViewController = host; window.makeKeyAndVisible()
                defer { window.isHidden = true; withExtendedLifetime(fixture) {} }
                try await Task.sleep(nanoseconds: 1_500_000_000)
                host.view.layoutIfNeeded()
                let scroll = try XCTUnwrap(scrollViews(in: host.view).first)
                let viewport = scroll.convert(scroll.bounds, to: window)
                if handle?.contains("100000") == true {
                    let first = try XCTUnwrap(builder.frames["0"])
                    XCTAssertGreaterThan(first.maxY, 0)
                    XCTAssertLessThan(first.minY, window.bounds.maxY, "Oversized handle must leave products visible")
                    XCTAssertEqual(content.variables?.frameUI?.dragHandle?.height, 64)
                    XCTAssertEqual(content.variables?.frameUI?.dragHandle?.margin.top, 64)
                }
                let painted = try paintedHandle(in: host.view)
                if handle == nil || handle?.contains("false") == true {
                    XCTAssertNil(painted)
                } else {
                    XCTAssertNotNil(painted)
                    if handle == #"{"style":{"visible":true}}"# {
                        XCTAssertEqual((painted?.width ?? 0), 36, accuracy: 2)
                        XCTAssertEqual((painted?.height ?? 0), 4, accuracy: 1)
                    }
                }
                tops.append(viewport.minY + scroll.adjustedContentInset.top)
                let maximum = host.view.safeAreaLayoutGuide.layoutFrame.height
                let handleHeight = content.variables?.frameUI?.dragHandle.map { min($0.height + $0.margin.top + $0.margin.bottom, maximum / 4) } ?? 0
                if count == 12 {
                    XCTAssertEqual(scroll.bounds.height - scroll.adjustedContentInset.top - scroll.adjustedContentInset.bottom, maximum - handleHeight, accuracy: 1)
                    XCTAssertTrue(scroll.isScrollEnabled)
                    let before = try XCTUnwrap(builder.frames["0"])
                    scroll.setContentOffset(CGPoint(x: 0, y: 100), animated: false)
                    settle(host)
                    XCTAssertEqual(try paintedHandle(in: host.view), painted, "Handle must stay fixed while products scroll")
                    XCTAssertEqual(scroll.convert(scroll.bounds, to: window).minY, viewport.minY, accuracy: 1)
                    XCTAssertLessThan(try XCTUnwrap(builder.frames["0"]).minY, before.minY - 90)
                } else {
                    XCTAssertFalse(scroll.isScrollEnabled)
                    let sheetTop = viewport.minY - handleHeight
                    XCTAssertGreaterThanOrEqual(sheetTop, host.view.safeAreaInsets.top - 1)
                }
                XCTAssertGreaterThan(scroll.bounds.height, 0)
            }
            XCTAssertEqual(tops[0], tops[1], accuracy: 1)
            if count == 12 { XCTAssertEqual(tops[2] - tops[0], 26, accuracy: 1) }
            // Short content keeps its viewport height; chrome extends the sheet upwards.
            if count == 1 { XCTAssertEqual(tops[2], tops[0], accuracy: 1) }
        }
    }
}
