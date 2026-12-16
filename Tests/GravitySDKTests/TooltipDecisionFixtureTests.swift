import UIKit

@testable import GravitySDK

#if !CANONICAL_HOSTED
  import XCTest
#endif

final class TooltipDecisionFixtureTests: XCTestCase {
  private func rect(_ value: Any) -> CGRect {
    let d = value as! [String: Double]
    return CGRect(x: d["x"]!, y: d["y"]!, width: d["width"]!, height: d["height"]!)
  }
  @MainActor func runGeometry(_ vector: [String: Any]) throws {
    do {
      let id = vector["id"] as! String
      let input = vector["input"] as! [String: Any]
      let expected = vector["expectedOutcome"] as! [String: Any]
      let safe = rect(input["visibleArea"]!)
      let anchor = rect(input["anchorRect"]!)
      if let screen = input["screenRect"], let insets = input["insets"] as? [String: Double] {
        let area = rect(screen).inset(
          by: UIEdgeInsets(
            top: insets["top"]!, left: insets["left"]!, bottom: insets["bottom"]!,
            right: insets["right"]!))
        let computed = TooltipKeyboardState.safeRectangle(
          area, observed: input["keyboardRect"].map(rect), native: nil, requiresKnownFrame: false)
        XCTAssertEqual(computed, safe, id)
      }
      let clip = (input["clipRect"] as? [String: Any]).map(rect) ?? safe
      let visible = anchor.intersection(clip).intersection(safe)
      let host = UIViewController()
      let window = UIWindow(frame: input["screenRect"].map(rect) ?? safe)
      window.rootViewController = host
      window.makeKeyAndVisible()
      let view = GravityAnchorView(selector: id)
      view.frame = anchor
      host.view.addSubview(view)
      defer {
        view.removeFromSuperview()
        window.isHidden = true
        window.rootViewController = nil
      }
      let fraction = try XCTUnwrap(view.anchorRegistration).visibleFraction(
        clippingTo: clip.intersection(safe))
      if expected["shown"] as? Bool == false {
        XCTAssertLessThan(fraction, 0.5, id)
        return
      }
      XCTAssertGreaterThanOrEqual(fraction, 0.5, id)
      let variables = try JSONDecoder().decode(
        Variables.self, from: JSONSerialization.data(withJSONObject: input["config"]!))
      let settings = TooltipSettings(variables: variables)
      let intrinsic = input["bodyIntrinsicSize"] as? [String: Double] ?? ["height": 80]
      var measurementWidth: CGFloat = 0
      var naturalHeight: CGFloat = 0
      let (geometry, size) = TooltipDecisionGeometry.measure(
        anchor: visible, safe: safe, settings: settings,
        rtl: input["rtl"] as? Bool ?? false
      ) { limit in
        measurementWidth = limit.width
        let table =
          (input["bodyMeasurement"] as? [String: Any])?["heightByMaximumWidth"]
          as? [[String: Double]] ?? []
        naturalHeight =
          table.first { abs($0["maximumWidth"]! - limit.width) < 0.001 }?["height"] ?? intrinsic[
            "height"]!
        return CGSize(width: limit.width, height: naturalHeight)
      }
      let outer = try XCTUnwrap(geometry.rect, id)
      let tip = try XCTUnwrap(geometry.tip, id)
      var body = outer
      switch geometry.direction {
      case .bottom: body.origin.y += settings.arrowHeight
      case .right: body.origin.x += settings.arrowHeight
      default: break
      }
      body.size = size
      if let width = expected["measurementWidth"] as? Double {
        XCTAssertEqual(measurementWidth, width, accuracy: 0.5, id)
      }
      if let scrolls = expected["contentScrollsVertically"] as? Bool {
        XCTAssertEqual(naturalHeight > size.height, scrolls, id)
      }
      if let wraps = expected["textWraps"] as? Bool {
        XCTAssertEqual(naturalHeight > intrinsic["height"]!, wraps, id)
      }
      let frame = rect(expected["bodyFrame"]!)
      let arrow = expected["arrowTip"] as! [String: Double]
      if let width = expected["arrowWidth"] as? Double {
        XCTAssertEqual(geometry.arrowWidth, width, accuracy: 0.5, id)
      }
      if let height = expected["arrowHeight"] as? Double {
        XCTAssertEqual(geometry.arrowHeight, height, accuracy: 0.5, id)
      }
      XCTAssertEqual(geometry.direction.rawValue, expected["side"] as? String, id)
      for (actual, value) in [
        (body.minX, frame.minX), (body.minY, frame.minY), (body.width, frame.width),
        (body.height, frame.height),
        (outer.minX + tip.x, arrow["x"]!), (outer.minY + tip.y, arrow["y"]!),
      ] {
        XCTAssertEqual(actual, value, accuracy: 0.5, id)
      }
    }
  }

}
