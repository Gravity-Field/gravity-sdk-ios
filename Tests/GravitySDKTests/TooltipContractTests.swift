import XCTest
@testable import GravitySDK

final class TooltipContractTests: XCTestCase {
    func fixture(_ name: String) throws -> [[String: JSONValue]] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json"))
        return try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: url))["vectors"]!.arrayValue!.map { $0.objectValue! }
    }

    func testSharedParsingVectors() throws {
        for v in try fixture("tooltip-parsing") {
            let input = v["input"]!.objectValue!
            let expected = v["expectedOutcome"]!["effective"]!.objectValue!
            let variables = try JSONDecoder().decode(Variables.self, from: JSONEncoder().encode(input))
            XCTAssertEqual(variables.raw, input)
            let effective = TooltipSettings(variables: variables)
            XCTAssertEqual(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(effective.fixtureValue)), .object(expected), v["id"]!.stringValue!)
        }
    }

    func testSharedGeometryVectors() throws {
        for v in try fixture("tooltip-geometry") {
            let i = v["input"]!, e = v["expectedOutcome"]!
            let result = TooltipGeometry.fixture(i)
            XCTAssertEqual(result.rect != nil, e["shown"]!.boolValue!, v["id"]!.stringValue!)
            var impressions = 0, visible = 0
            let session = ModalImpressionSession(confirm: { visible += 1; return true }, release: {})
            let appearance = TooltipAppearance(session: session, onImpression: { impressions += 1 })
            appearance.attach(result); appearance.sample(visible: true); appearance.sample(visible: true)
            XCTAssertEqual(impressions, e["impressions"]!.intValue!, v["id"]!.stringValue!)
            XCTAssertEqual(visible, e["visibleImpressions"]!.intValue!, v["id"]!.stringValue!)
            XCTAssertEqual(result.reason, e["reason"]?.stringValue)
            if let rect = result.rect {
                let er = e["rect"]!
                XCTAssertEqual(rect.minX, er["x"]!.doubleValue!, accuracy: 0.001)
                XCTAssertEqual(rect.minY, er["y"]!.doubleValue!, accuracy: 0.001)
                XCTAssertEqual(rect.width, er["width"]!.doubleValue!, accuracy: 0.001)
                XCTAssertEqual(rect.height, er["height"]!.doubleValue!, accuracy: 0.001)
                XCTAssertEqual(result.direction.rawValue, e["direction"]!.stringValue!)
                XCTAssertEqual(result.arrowDirection.rawValue, e["arrow"]!["direction"]!.stringValue!)
                XCTAssertEqual(result.arrowWidth, e["arrow"]!["baseWidth"]!.doubleValue!, accuracy: 0.001)
                XCTAssertEqual(result.arrowHeight, e["arrow"]!["height"]!.doubleValue!, accuracy: 0.001)
                XCTAssertEqual(result.tip!.x, e["arrow"]!["tipInTooltip"]!["x"]!.doubleValue!, accuracy: 0.001)
                XCTAssertEqual(result.tip!.y, e["arrow"]!["tipInTooltip"]!["y"]!.doubleValue!, accuracy: 0.001)
            }
        }
    }

    func testRTLPlacementUsesPhysicalStartAndArrowTarget() throws {
        let vector = try XCTUnwrap(fixture("tooltip-geometry").first { $0["id"]?.stringValue == "C-G025" })
        XCTAssertEqual(vector["input"]?["layoutDirection"]?.stringValue, "rtl")
        let geometry = TooltipGeometry.fixture(vector["input"]!)
        XCTAssertEqual(geometry.direction, .bottom)
        XCTAssertEqual(geometry.rect?.minX, 140)
        XCTAssertEqual(geometry.tip?.x, 50)
    }

    func testSharedMeasurementVectors() throws {
        for v in try fixture("tooltip-measurement") {
            let input = v["input"]!, expected = v["expectedOutcome"]!
            let settings = try settingsForMeasurement(input)
            if let responses = input["measureResponses"]?.arrayValue {
                let anchor = rect(input["anchorRect"]!)
                let safe = CGRect(origin: .zero, size: size(input["screen"]!))
                var limits: [CGSize] = []
                let measurement = TooltipGeometry.measureDetailed(anchor: anchor, safe: safe, settings: settings) { limit in
                    limits.append(limit)
                    let response = responses[min(limits.count - 1, responses.count - 1)]
                    return CGSize(width: number(response["bodyWidth"]), height: number(response["bodyHeight"]))
                }
                XCTAssertEqual(limits.map(\.width), expected["bodyWidthLimits"]!.arrayValue!.map { number($0) }, v["id"]!.stringValue!)
                XCTAssertEqual(measurement.bodyLimits, limits)
                XCTAssertEqual(measurement.geometry.direction.rawValue, expected["selectedSide"]!.stringValue!)
                XCTAssertEqual(measurement.geometry.rect?.size, size(expected["outerSize"]!))
                XCTAssertEqual(measurement.sideReconsideredAfterSecondMeasure, expected["sideReconsideredAfterSecondMeasure"]!.boolValue!)
                XCTAssertEqual(limits.count, responses.count)
            } else {
                let safe = CGSize(width: number(input["safeWidth"]), height: number(input["safeHeight"]))
                let measurement = TooltipGeometry.initialMeasurement(safe: safe, settings: settings) { _ in
                    size(input["measuredBody"]!)
                }
                XCTAssertEqual(measurement.limit.width, number(expected["initialBodyWidthLimit"]))
                XCTAssertEqual(measurement.limit.height, number(expected["maxBodyHeight"]))
                XCTAssertEqual(measurement.outerSize.width, number(expected["outerWidth"]))
                XCTAssertEqual(measurement.scrollsVertically, expected["bodyScrollsVertically"]!.boolValue!)
            }
        }
    }

    func testRemeasurementKeepsSelectedSideEvenWhenWrappedBodyWouldFitRequestedSide() throws {
        let input: JSONValue = .object(["direction": .string("left")])
        let settings = try settingsForMeasurement(input)
        var limits: [CGSize] = []
        let (geometry, _) = TooltipGeometry.measure(anchor: CGRect(x: 170, y: 300, width: 40, height: 40),
            safe: CGRect(x: 0, y: 0, width: 400, height: 800), settings: settings) { limit in
            limits.append(limit)
            return limits.count == 1 ? CGSize(width: 193, height: 100) : CGSize(width: 140, height: 180)
        }
        XCTAssertEqual(limits.map(\.width), [280, 175])
        XCTAssertEqual(geometry.direction, .right)
        XCTAssertEqual(geometry.rect, CGRect(x: 218, y: 230, width: 147, height: 180))
    }

    func testOffscreenAnchorDoesNotInvokeBodyMeasurement() throws {
        let settings = try settingsForMeasurement(.object([:]))
        var calls = 0
        let (geometry, _) = TooltipGeometry.measure(anchor: CGRect(x: 500, y: 300, width: 40, height: 40),
            safe: CGRect(x: 0, y: 0, width: 400, height: 800), settings: settings) { _ in
            calls += 1
            return CGSize(width: 100, height: 100)
        }
        XCTAssertNil(geometry.rect)
        XCTAssertEqual(calls, 0)
    }

    func testMalformedTooltipObjectsAreAbsent() throws {
        let variables = try JSONDecoder().decode(Variables.self, from: Data(#"{"tooltipConfig":[],"positioning":false,"frameUI":{"container":{},"arrow":3}}"#.utf8))
        XCTAssertNil(variables.tooltipConfig)
        XCTAssertNil(variables.positioning)
        XCTAssertNil(variables.frameUI?.arrow)
    }

    func testDimensionsRejectInvalidUnitsAndNonFiniteValues() throws {
        for value in ["8pxpx", "p8px", "NaN", "Infinity", "-Infinity", "8em"] {
            let input: [String: JSONValue] = ["tooltipConfig": .object(["maxWidth": .string(value)])]
            let variables = try JSONDecoder().decode(Variables.self, from: JSONEncoder().encode(input))
            XCTAssertEqual(TooltipSettings(variables: variables).config.maxWidth, 280, value)
        }
    }

    func testInvalidHexColorsDemoteInsteadOfAcceptingNumericSigns() throws {
        for color in ["#+12345", "#-12345", "#gggggg", "#12345", "blue"] {
            let raw: [String: JSONValue] = ["tooltipConfig": .object(["backdropColor": .string(color)]),
                "frameUI": .object(["arrow": .object(["color": .string(color)])])]
            let settings = TooltipSettings(variables: try JSONDecoder().decode(Variables.self, from: JSONEncoder().encode(raw)))
            XCTAssertEqual(settings.config.backdropColor, "#0000004d", color)
            XCTAssertNil(settings.arrow?.color)
        }
    }

    private func number(_ value: JSONValue?) -> CGFloat { value?.doubleValue ?? 0 }
    private func rect(_ value: JSONValue) -> CGRect {
        CGRect(x: number(value["x"]), y: number(value["y"]), width: number(value["width"]), height: number(value["height"]))
    }
    private func size(_ value: JSONValue) -> CGSize { CGSize(width: number(value["width"]), height: number(value["height"])) }
    private func settingsForMeasurement(_ input: JSONValue) throws -> TooltipSettings {
        let raw: [String: JSONValue] = ["tooltipConfig": .object(["maxWidth": input["maxWidth"] ?? .integer(280), "arrowSize": input["arrowHeight"] ?? .integer(8)]),
            "positioning": .object(["direction": input["direction"] ?? .string("bottom"), "offset": input["offset"] ?? .integer(8)])]
        return TooltipSettings(variables: try JSONDecoder().decode(Variables.self, from: JSONEncoder().encode(raw)))
    }

    func testAttachedGateSurvivesAcknowledgementAndTimeout() {
        var now: TimeInterval = 0
        let gate = InAppPresentationGate(now: { now })
        let request = gate.passiveRequest()
        let reservation = gate.reserve(campaignId: "campaign", request: request)!
        XCTAssertTrue(gate.present(reservation, contentIds: ["content"]) { true })
        gate.attached(contentId: "content")
        gate.visible(contentId: "content", durable: true)
        gate.acknowledged(contentId: "content")
        now = 120
        XCTAssertNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()))
        gate.detached(contentId: "content")
        XCTAssertNotNil(gate.reserve(campaignId: "campaign", request: gate.passiveRequest()))
    }
}

private extension TooltipGeometry {
    static func fixture(_ i: JSONValue) -> Self {
        func n(_ v: JSONValue?, _ fallback: Double = 0) -> Double { v?.doubleValue ?? fallback }
        let a = i["anchorRect"]!, screen = i["screen"]!, insets = i["safeArea"]!
        let safe = CGRect(x: n(insets["left"]), y: n(insets["top"]), width: n(screen["width"]) - n(insets["left"]) - n(insets["right"]), height: n(screen["height"]) - n(insets["top"]) - n(insets["bottom"]) - n(i["keyboardHeight"]))
        let s = i["tooltipSize"]!, p = i["preferredMeasuredSize"] ?? s, position = i["positioning"]!, arrow = i["arrow"]!
        return resolve(anchor: CGRect(x:n(a["x"]),y:n(a["y"]),width:n(a["width"]),height:n(a["height"])), safe:safe,
            size:CGSize(width:n(s["width"]),height:n(s["height"])), preferred:CGSize(width:n(p["width"]),height:n(p["height"])),
            direction:TooltipDirection(rawValue:position["direction"]?.stringValue ?? "bottom") ?? .bottom,
            alignment:TooltipAlignment(rawValue:position["alignment"]?.stringValue ?? "center") ?? .center,
            offset:n(position["offset"],8),allowFlip:position["allowFlip"]?.boolValue ?? true,
            arrowAlignment:TooltipAlignment(rawValue:arrow["alignment"]?.stringValue ?? "center") ?? .center,
            arrowWidth:n(arrow["width"],16),arrowHeight:n(arrow["height"],8),radius:n(arrow["cornerRadius"],8),maxWidth:n(i["maxWidth"],280))
    }
}

private extension TooltipSettings {
    var fixtureValue: JSONValue {
        .object(["position": .string(config.position), "arrowPosition": .string(config.arrowPosition.rawValue),
            "distanceFromAnchor": .number(config.distanceFromAnchor), "arrowSize": .number(config.arrowSize),
            "dismissOnTapOutside": .bool(config.dismissOnTapOutside), "autoDismissSeconds": .number(config.autoDismissSeconds),
            "showBackdrop": .bool(config.showBackdrop), "backdropColor": .string(config.backdropColor), "maxWidth": .number(config.maxWidth),
            "effectivePosition": .string(direction.rawValue), "effectiveAlignment": .string(alignment.rawValue),
            "effectiveOffset": .number(offset), "allowFlip": .bool(allowFlip),
            "arrow": .object(["width": .number(arrowWidth), "height": .number(arrowHeight),
                              "alignment": .string(arrowAlignment.rawValue), "color": arrow?.color.map(JSONValue.string) ?? .null])])
    }
}


extension TooltipContractTests {
    func testTooltipToleranceDoesNotRelaxOrdinaryFrameDecoding() throws {
        for value in ["wrong", ["container": "wrong"]] as [Any] {
            let data = try JSONSerialization.data(withJSONObject: ["frameUI": value])
            XCTAssertThrowsError(try JSONDecoder().decode(Variables.self, from: data))
        }
    }
}

extension TooltipContractTests {
    func testCurrentAndPendingAnchorVisibilityPoliciesAreIsolated() {
        for policy in [TooltipAppearance.VisibilityPolicy.attachedFrame, .anchorHalfVisible] {
            var visible = 0, impressions = 0
            let session = ModalImpressionSession(confirm: { visible += 1; return true }, release: {})
            let appearance = TooltipAppearance(session: session, visibilityPolicy: policy, onImpression: { impressions += 1 })
            let geometry = TooltipGeometry(direction: .bottom, rect: CGRect(x: 0, y: 0, width: 100, height: 50), tip: nil)
            appearance.attach(geometry)
            appearance.sample(visible: false, anchorVisibleFraction: 1)
            XCTAssertEqual(visible, 0)
            appearance.sample(visible: true, anchorVisibleFraction: 0.49)
            XCTAssertEqual(visible, policy == .attachedFrame ? 1 : 0)
            appearance.sample(visible: true, anchorVisibleFraction: 0.5)
            appearance.sample(visible: true, anchorVisibleFraction: 1)
            XCTAssertEqual(visible, 1)
            XCTAssertEqual(impressions, 1)
        }
    }
}

extension TooltipContractTests {
    func testToleratedTooltipFrameFailureLogsOneLocalWarning() throws {
        let fixture = TemporarySDKFixture()
        let sdk = fixture.initialize()
        let messages = BatchRecord<String>()
        sdk.logListener = { _, message in messages.append(message) }
        GravityLogger.configure(.info)
        defer { sdk.logListener = nil; GravityLogger.configure(.error) }
        let missing = try JSONDecoder().decode(Variables.self, from: Data(#"{"tooltipConfig":{},"frameUI":null}"#.utf8))
        XCTAssertNil(missing.frameUI)
        XCTAssertTrue(messages.values.isEmpty)
        let broken = try JSONDecoder().decode(Variables.self, from: Data(#"{"tooltipConfig":{},"frameUI":{"container":"broken"}}"#.utf8))
        XCTAssertNil(broken.frameUI, "malformed optional tooltip styling remains tolerated")
        XCTAssertEqual(messages.values.filter { $0.contains("frameUI") && $0.contains("Warning") }.count, 1)
    }
}
