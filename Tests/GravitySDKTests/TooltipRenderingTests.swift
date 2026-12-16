import XCTest
import UIKit
@testable import GravitySDK

final class TooltipRenderingTests: XCTestCase {
    @MainActor func testArrowInteriorRendersItsConfiguredFillForEveryDirectionAndOutline() throws {
        for direction in [TooltipDirection.top, .bottom, .left, .right] {
            for outlined in [false, true] {
                let fixture = TemporarySDKFixture(apiKey: UUID().uuidString, section: "arrow-pixels")
                let sdk = fixture.initialize()
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
                let host = UIViewController()
                host.view.backgroundColor = .white
                window.rootViewController = host; window.makeKeyAndVisible()
                let anchor = GravityAnchorView(selector: "arrow-pixels")
                anchor.frame = CGRect(x: 180, y: 300, width: 40, height: 40)
                host.view.addSubview(anchor)
                var style: [String: Any] = ["backgroundColor": "#ffe0b2", "cornerRadius": 8]
                if outlined { style["outlineColor"] = "#90caf9" }
                let variables = try JSONDecoder().decode(Variables.self, from: JSONSerialization.data(withJSONObject: [
                    "positioning": ["direction": direction.rawValue, "allowFlip": false],
                    "tooltipConfig": ["maxWidth": 140],
                    "frameUI": ["container": ["style": style], "arrow": ["width": 24, "height": 16, "color": "#263238"]],
                    "elements": [["type": "text", "text": "Pixel test"]]
                ]))
                let tooltip = GravityTooltipPresentation(sdk: sdk, host: host,
                    anchor: try XCTUnwrap(anchor.anchorRegistration),
                    content: CampaignContent(contentId: "arrow-pixels", deliveryMethod: .tooltip, contentType: "native", step: nil, variables: variables),
                    campaign: Campaign(), pageContext: PageContext(type: .homepage, data: [], location: "homepage"),
                    valid: { true }, visibleFrame: { _, _ in false }, announce: { _, _, _ in }, didRemove: { _ in })
                defer {
                    tooltip.invalidate(); anchor.removeFromSuperview(); window.isHidden = true; window.rootViewController = nil
                    withExtendedLifetime(fixture) {}
                }
                XCTAssertTrue(tooltip.attach())
                for phase in ["initial", "relayout"] {
                    if phase == "relayout" { anchor.frame.origin.x += 8; tooltip.frame() }
                    let geometry = try XCTUnwrap(tooltip.observedGeometry)
                    XCTAssertEqual(geometry.direction, direction)
                    let outer = try XCTUnwrap(geometry.rect), localTip = try XCTUnwrap(geometry.tip)
                    var point = CGPoint(x: outer.minX + localTip.x, y: outer.minY + localTip.y)
                    switch direction {
                    case .bottom: point.y += geometry.arrowHeight / 2
                    case .top: point.y -= geometry.arrowHeight / 2
                    case .right: point.x += geometry.arrowHeight / 2
                    case .left: point.x -= geometry.arrowHeight / 2
                    }
                    let root = tooltip.overlayView
                    let scroll = try XCTUnwrap(root.subviews.compactMap { $0 as? UIScrollView }.first)
                    XCTAssertFalse(scroll.frame.contains(point), "Sample is inside the arrow, outside the hosting scroll view")
                    let fill = try XCTUnwrap(root.layer.sublayers?.compactMap { $0 as? CAShapeLayer }.first {
                        $0.shadowOpacity == 0 && $0.strokeColor == nil && $0.mask == nil && $0.path != nil
                    })
                    let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
                    let rendered = UIGraphicsImageRenderer(size: window.bounds.size, format: format).image { ctx in
                        window.layer.render(in: ctx.cgContext)
                    }
                    let pixel = try XCTUnwrap(rendered.cgImage?.cropping(to: CGRect(x: floor(point.x), y: floor(point.y), width: 1, height: 1)))
                    var rgba = [UInt8](repeating: 0, count: 4)
                    try rgba.withUnsafeMutableBytes { bytes in
                        let ctx = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1,
                            bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                        ctx.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                    }
                    let label = "\(direction.rawValue) outlined=\(outlined) \(phase)"
                    print("ARROW PIXEL \(label) rgba=\(rgba) fill=\(String(describing: fill.fillColor?.components)) contains=\(fill.path?.contains(point) == true) frame=\(fill.frame) masksToBounds=\(fill.masksToBounds) scroll=\(scroll.frame)")
                    for (actual, expected) in zip(rgba, [38, 50, 56, 255]) {
                        XCTAssertEqual(Int(actual), expected, label)
                    }
                    let attachment = XCTAttachment(image: rendered); attachment.name = "arrow-\(label)"; attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }
        }
    }

    @MainActor private func make(text: String = "Hi", style: [String: Any] = [:], visibleFrame: @escaping (UIView, UIWindow) -> Bool = { _, _ in false }, scrolling: Bool = false, navigation: Bool = false, direction: String = "bottom", anchorY: CGFloat = 300, measuredHeight: (() -> CGFloat)? = nil) throws -> (TemporarySDKFixture, UIWindow, GravityAnchorView, GravityTooltipPresentation) {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        if let measuredHeight {
            let environment = TooltipEnvironment()
            environment.measure = { CGSize(width: $0.width, height: measuredHeight()) }
            sdk.tooltipEnvironment = environment
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        let host = UIViewController()
        window.rootViewController = navigation ? UINavigationController(rootViewController: host) : host
        window.makeKeyAndVisible(); window.layoutIfNeeded()
        let anchor = GravityAnchorView(selector: "rendering")
        anchor.frame = CGRect(x: 180, y: anchorY, width: 40, height: 40)
        if scrolling {
            let scroll = UIScrollView(frame: window.bounds)
            scroll.contentSize = CGSize(width: 400, height: 1600)
            scroll.contentInsetAdjustmentBehavior = .never
            host.view.addSubview(scroll)
            anchor.frame.origin.y = 700
            scroll.addSubview(anchor)
            scroll.contentOffset.y = 400
        } else { host.view.addSubview(anchor) }
        let variables = try JSONDecoder().decode(Variables.self, from: JSONSerialization.data(withJSONObject: [
            "frameUI": ["container": ["style": style.merging(["outlineColor": "#ff0000"]) { current, _ in current }]],
            "positioning": ["direction": direction],
            "elements": [["type": "text", "text": text]]
        ]))
        let content = CampaignContent(contentId: "rendering", deliveryMethod: .tooltip, contentType: "test", step: nil, variables: variables)
        let tooltip = GravityTooltipPresentation(sdk: sdk, host: host,
            anchor: try XCTUnwrap(GravityAnchorRegistry.registration(selector: "rendering")), content: content,
            campaign: Campaign(), pageContext: PageContext(type: .other, data: [], location: ""),
            valid: { true }, visibleFrame: visibleFrame, announce: { _, _, _ in }, didRemove: { _ in })
        XCTAssertTrue(tooltip.attach())
        return (fixture, window, anchor, tooltip)
    }
    @MainActor func testShortAndLongBodiesUseConfiguredBoundedWidth() throws {
        for text in ["Hi", String(repeating: "Wrapping content ", count: 40)] {
            let (fixture, window, anchor, tooltip) = try make(text: text)
            _ = fixture
            let width = try XCTUnwrap(tooltip.outerRect).width
            XCTAssertEqual(width, 280, accuracy: 0.5, "D3 uses the final configured width even for short text")
            tooltip.close(); anchor.removeFromSuperview(); window.isHidden = true
        }
    }
    @MainActor func testContainerDimensionsBoundViewportAndKeepOverflowScrollable() throws {
        for (size, expected) in [(["width": 160, "height": 100], CGSize(width: 280, height: 445)),
                                 (["width": 1000, "height": 1000], CGSize(width: 280, height: 445))] {
            let (fixture, window, anchor, tooltip) = try make(text: String(repeating: "Content ", count: 200), style: ["size": size])
            _ = fixture
            let root = try XCTUnwrap(window.subviews.first { $0.accessibilityIdentifier == "gravity.tooltip" })
            let scroll = try XCTUnwrap(root.subviews.compactMap { $0 as? UIScrollView }.first)
            XCTAssertEqual(scroll.frame.width, expected.width, accuracy: 0.5)
            XCTAssertLessThanOrEqual(scroll.frame.height, expected.height)
            XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
            tooltip.close(); anchor.removeFromSuperview(); window.isHidden = true
        }
    }
    @MainActor func testTooltipScrollDoesNotCompeteForStatusBarScrollToTop() throws {
        let (fixture, window, anchor, tooltip) = try make()
        _ = fixture
        let root = try XCTUnwrap(window.subviews.first { $0.accessibilityIdentifier == "gravity.tooltip" })
        XCTAssertFalse(try XCTUnwrap(root.subviews.compactMap { $0 as? UIScrollView }.first).scrollsToTop)
        tooltip.close(); anchor.removeFromSuperview(); window.isHidden = true
    }
    @MainActor func testUnchangedFramesSkipBodyMeasurementAndChangesInvalidateCache() throws {
        let (fixture, window, anchor, tooltip) = try make()
        _ = fixture
        tooltip.frame()
        let count = tooltip.bodyMeasurementCount
        let before = tooltip.outerRect
        for _ in 0..<20 { tooltip.frame() }
        XCTAssertEqual(tooltip.bodyMeasurementCount, count)
        anchor.frame.origin.y += 40
        tooltip.frame()
        XCTAssertNotEqual(tooltip.outerRect, before)
        XCTAssertGreaterThan(tooltip.bodyMeasurementCount, count)
        let moved = tooltip.bodyMeasurementCount
        for _ in 0..<20 { tooltip.frame() }
        XCTAssertEqual(tooltip.bodyMeasurementCount, moved)
        window.overrideUserInterfaceStyle = .dark
        tooltip.frame()
        XCTAssertGreaterThan(tooltip.bodyMeasurementCount, moved, "Appearance changes refresh the measured content")
        tooltip.close(); anchor.removeFromSuperview(); window.isHidden = true
    }

    @MainActor func testScrollObservationKeepsChosenSideWhileContentIsMeasured() throws {
        let (fixture, window, anchor, tooltip) = try make(scrolling: true)
        _ = fixture
        defer { tooltip.close(); anchor.removeFromSuperview(); window.isHidden = true }
        let scroll = try XCTUnwrap(anchor.superview as? UIScrollView)
        let before = try XCTUnwrap(tooltip.observedGeometry)
        let frame = try XCTUnwrap(before.rect)
        let measurements = tooltip.bodyMeasurementCount
        // The real UIScrollView bounds observer drives layoutChanged, without a test frame tick.
        scroll.contentOffset.y = 0
        let after = try XCTUnwrap(tooltip.observedGeometry)
        XCTAssertEqual(after.direction, before.direction)
        XCTAssertEqual(after.rect?.size, frame.size)
        XCTAssertEqual(try XCTUnwrap(after.rect).minY, frame.minY + 400, accuracy: 0.5)
        XCTAssertGreaterThan(tooltip.bodyMeasurementCount, measurements)
        scroll.contentOffset.y = 400
        XCTAssertEqual(tooltip.observedGeometry?.rect, frame)
        XCTAssertGreaterThan(tooltip.bodyMeasurementCount, measurements)
    }

    @MainActor func testGrowingMeasuredContentResizesOnChosenSideWithoutOverlappingArrowOrAnchor() throws {
        var height: CGFloat = 80
        let (fixture, window, anchor, tooltip) = try make(direction: "top", measuredHeight: { height })
        _ = fixture
        defer { tooltip.close(); anchor.removeFromSuperview(); window.isHidden = true }
        let root = try XCTUnwrap(window.subviews.first { $0.accessibilityIdentifier == "gravity.tooltip" })
        let viewport = try XCTUnwrap(root.subviews.compactMap { $0 as? UIScrollView }.first)
        XCTAssertEqual(viewport.frame.height, 80)
        height = 400
        // The content-size observer and anchor layout observer share this invalidation path.
        anchor.anchorRegistration?.layoutChanged()
        XCTAssertEqual(tooltip.observedGeometry?.direction, .top)
        let safe = try XCTUnwrap(anchor.anchorRegistration?.visibleArea)
        let limit = anchor.convert(anchor.bounds, to: window).minY - safe.minY - 16 - 16
        XCTAssertEqual(viewport.frame.height, limit, accuracy: 0.5)
        XCTAssertEqual(viewport.contentSize.height, 400, accuracy: 0.5)
        XCTAssertGreaterThan(viewport.contentSize.height, viewport.bounds.height)
        XCTAssertEqual(viewport.frame.maxY, anchor.convert(anchor.bounds, to: window).minY - 16, accuracy: 0.5)
        XCTAssertTrue(viewport.clipsToBounds)
        height = 40
        window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        tooltip.frame()
        XCTAssertEqual(viewport.frame.height, 40, accuracy: 0.5)
        XCTAssertEqual(tooltip.observedGeometry?.direction, .top)
    }

    @MainActor func testTallBodyKeepsChoiceHeightLimitOnStaticRemeasureScrollAndGrowth() throws {
        var height: CGFloat = 600
        let (fixture, window, anchor, tooltip) = try make(measuredHeight: { height })
        defer { tooltip.close(); anchor.removeFromSuperview(); window.isHidden = true; withExtendedLifetime(fixture) {} }
        let viewport = try XCTUnwrap(tooltip.overlayView.subviews.compactMap { $0 as? UIScrollView }.first)
        let before = viewport.frame
        let safe = try XCTUnwrap(anchor.anchorRegistration?.visibleArea)
        let choiceLimit = safe.maxY - 16 - anchor.convert(anchor.bounds, to: window).maxY - 16
        XCTAssertEqual(tooltip.observedGeometry?.direction, .bottom)
        XCTAssertEqual(before.height, choiceLimit, accuracy: 0.5)
        anchor.anchorRegistration?.layoutChanged()
        XCTAssertEqual(viewport.frame, before, "Static invalidation must retain D3's chosen-side limit")
        anchor.frame.origin.y += 1
        tooltip.frame()
        XCTAssertEqual(viewport.frame.height, choiceLimit, accuracy: 0.5)
        XCTAssertEqual(viewport.frame.maxY, before.maxY + 1, accuracy: 0.5, "Scrolling retains the choice-time limit")
        height = 80
        anchor.frame.origin.y -= 1
        tooltip.frame()
        XCTAssertEqual(viewport.frame.height, 80, accuracy: 0.5)
        height = 900
        anchor.anchorRegistration?.layoutChanged()
        XCTAssertEqual(viewport.frame.height, choiceLimit, accuracy: 0.5)
        XCTAssertLessThanOrEqual(viewport.frame.maxY, safe.maxY - 16 + 0.5)
        XCTAssertEqual(viewport.contentSize.height, 900, accuracy: 0.5)
        // More room may enlarge the viewport, but the cached choice limit must not ratchet up.
        anchor.frame.origin.y -= 100
        tooltip.frame()
        XCTAssertEqual(viewport.frame.height, choiceLimit + 100, accuracy: 0.5)
        anchor.frame.origin.y += 100
        tooltip.frame()
        XCTAssertEqual(viewport.frame.height, choiceLimit, accuracy: 0.5)
        XCTAssertTrue(viewport.clipsToBounds)
    }

    @MainActor func testExhaustedHorizontalRoomRechoosesWithoutTransientHide() throws {
        let (fixture, window, anchor, tooltip) = try make(direction: "left", measuredHeight: { 80 })
        defer { tooltip.close(); anchor.removeFromSuperview(); window.isHidden = true; withExtendedLifetime(fixture) {} }
        XCTAssertEqual(tooltip.observedGeometry?.direction, .left)
        anchor.frame.origin.x = 0
        // Observe the synchronous tracking path before another frame could reveal a D5 hide.
        XCTAssertFalse(tooltip.isHidden)
        XCTAssertFalse(tooltip.overlayView.isHidden)
        XCTAssertEqual(tooltip.observedGeometry?.direction, .right)
        XCTAssertTrue(tooltip.presentation.isOpen)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(anchor.anchorRegistration).visibleFraction(clippingTo: anchor.anchorRegistration?.visibleArea), 0.5)
    }

    @MainActor func testCollapsingNavigationBarKeepsChosenSide() throws {
        let (fixture, window, anchor, tooltip) = try make(navigation: true, direction: "top", anchorY: 130, measuredHeight: { 80 })
        _ = fixture
        defer { tooltip.close(); anchor.removeFromSuperview(); window.isHidden = true }
        let navigation = try XCTUnwrap(window.rootViewController as? UINavigationController)
        let safe = try XCTUnwrap(anchor.anchorRegistration?.visibleArea)
        XCTAssertEqual(tooltip.observedGeometry?.direction, .bottom)
        // Scrolling moves the anchor while the hosting bar collapses.
        anchor.frame.origin.y += navigation.navigationBar.bounds.height
        XCTAssertEqual(tooltip.observedGeometry?.direction, .bottom)
        navigation.setNavigationBarHidden(true, animated: false)
        window.layoutIfNeeded()
        tooltip.frame()
        XCTAssertNotEqual(anchor.anchorRegistration?.visibleArea, safe)
        XCTAssertEqual(tooltip.observedGeometry?.direction, .bottom)
        navigation.setNavigationBarHidden(false, animated: false)
        window.layoutIfNeeded()
        tooltip.frame()
        XCTAssertEqual(tooltip.observedGeometry?.direction, .bottom)
    }

    @MainActor func testRealDisplayFramesRemainCachedAfterInitialLayoutSettles() async throws {
        let sampled = expectation(description: "ten actual rendered frames")
        var frames = 0, settledCount = 0
        var current: GravityTooltipPresentation?
        let (fixture, window, anchor, tooltip) = try make(visibleFrame: { _, _ in
            frames += 1
            if frames == 3 { settledCount = current?.bodyMeasurementCount ?? 0 }
            if frames == 10 {
                XCTAssertEqual(current?.bodyMeasurementCount, settledCount)
                sampled.fulfill()
            }
            return false
        })
        current = tooltip; _ = fixture
        await fulfillment(of: [sampled], timeout: 5)
        tooltip.close(); anchor.removeFromSuperview(); window.isHidden = true
    }

    @MainActor func testArrowStrokeHasOnlyOuterSidesAndNoClosingBase() throws {
        let (fixture, window, anchor, tooltip) = try make()
        _ = fixture
        let root = try XCTUnwrap(window.subviews.first { $0.accessibilityIdentifier == "gravity.tooltip" })
        let stroke = try XCTUnwrap(root.layer.sublayers?.compactMap { $0 as? CAShapeLayer }.last { $0.strokeColor != nil && $0.lineWidth > 0 })
        var types: [CGPathElementType] = []
        try XCTUnwrap(stroke.path).applyWithBlock { types.append($0.pointee.type) }
        XCTAssertEqual(types, [.moveToPoint, .addLineToPoint, .addLineToPoint])
        tooltip.close(); anchor.removeFromSuperview(); window.isHidden = true
    }
    @MainActor func testArrowFillCoversTheBodyBorderAcrossItsBase() throws {
        let (fixture, window, anchor, tooltip) = try make()
        let root = try XCTUnwrap(window.subviews.first { $0.accessibilityIdentifier == "gravity.tooltip" })
        let scroll = try XCTUnwrap(root.subviews.compactMap { $0 as? UIScrollView }.first)
        let fill = try XCTUnwrap(root.layer.sublayers?.compactMap { $0 as? CAShapeLayer }.first {
            $0 !== root.layer.sublayers?.first && $0.path != nil && $0.strokeColor == nil && $0.shadowOpacity == 0
        })
        XCTAssertEqual(scroll.layer.borderWidth, 0, "A closed scroll-layer border would cross the arrow base")
        let outline = try XCTUnwrap(root.layer.sublayers?.compactMap { $0 as? CAShapeLayer }.first { $0.mask != nil })
        let mask = try XCTUnwrap(outline.mask as? CAShapeLayer)
        let base = CGPoint(x: scroll.frame.midX, y: scroll.frame.minY + 0.5)
        XCTAssertFalse(try XCTUnwrap(mask.path).contains(base, using: .evenOdd), "Body outline is masked out across the base")
        XCTAssertTrue(try XCTUnwrap(fill.path).contains(base), "Fill must cover the body border inside the arrow base")
        // Sample the rendered join too: an underlying red border must not cross it.
        var pixels = [UInt8](repeating: 0, count: 4 * 4 * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 4, height: 4,
                bitsPerComponent: 8, bytesPerRow: 16, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.translateBy(x: 2 - base.x, y: 2 - base.y)
            root.layer.render(in: context)
        }
        let center = (2 * 4 + 2) * 4
        XCTAssertLessThanOrEqual(Int(pixels[center]), Int(pixels[center + 1]) + 40,
            "The red body outline cannot cross the arrow join")
        tooltip.close(); anchor.removeFromSuperview(); window.isHidden = true
        withExtendedLifetime(fixture) {}
    }

}
