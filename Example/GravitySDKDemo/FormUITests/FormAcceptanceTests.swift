import XCTest
import UIKit

final class TooltipDemoAcceptanceTests: XCTestCase {
    private var app: XCUIApplication!
    override func tearDown() {
        app?.terminate()
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }
    private func open(_ name: String) {
        app = XCUIApplication()
        app.launchEnvironment = [:]
        app.launch()
        app.buttons["Tooltip & anchors"].tap()
        let row = app.buttons[name]
        for _ in 0..<8 {
            if row.exists && row.isHittable && row.frame.maxY < app.frame.maxY - 100 { break }
            app.swipeUp()
        }
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        row.tap()
        XCTAssertTrue(app.buttons[name == "Duplicate selector" ? "Request shared selector" : "Show tooltip"].waitForExistence(timeout: 5))
    }
    private func show() {
        app.buttons["Show tooltip"].tap()
        XCTAssertTrue(app.buttons["Close tooltip"].waitForExistence(timeout: 5))
    }
    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "tooltip-" + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
    func testEdgesAndCloseAndOutsideTap() {
        for name in ["Top edge", "Bottom edge", "Left edge", "Right edge"] {
            open(name); show(); capture(name)
            if name == "Top edge" {
                app.buttons["Outside host action"].tap()
                XCTAssertFalse(app.buttons["Close tooltip"].exists)
                XCTAssertTrue(app.staticTexts["Outside host action received"].exists)
            } else {
                app.buttons["Close tooltip"].tap()
                XCTAssertFalse(app.buttons["Close tooltip"].exists)
            }
            app.terminate()
        }
    }
    func testLongTextAndSDKDismissal() {
        open("Long text"); show(); capture("long-text")
        app.buttons["Dismiss via SDK"].tap()
        XCTAssertTrue(app.staticTexts["dismissInApp: true"].waitForExistence(timeout: 3))
    }
    func testRepeatedVisitsResetLocalCountersWithoutRestartingTheApp() {
        open("Top edge")
        for (index, name) in ["Top edge", "Long text", "Top edge"].enumerated() {
            if index > 0 {
                app.buttons[name].tap()
                XCTAssertTrue(app.buttons["Show tooltip"].waitForExistence(timeout: 5))
            }
            XCTAssertEqual(app.staticTexts["tooltip.choose-count"].label, "/choose for this selector: 0")
            show()
            XCTAssertTrue(app.staticTexts["Impressions: 1 · visible: 1 · closes: 0"].waitForExistence(timeout: 4))
            XCTAssertEqual(app.staticTexts["tooltip.choose-count"].label, "/choose for this selector: 1")
            app.buttons["Close tooltip"].tap()
            app.navigationBars.buttons.firstMatch.tap()
            XCTAssertTrue(app.buttons["Top edge"].waitForExistence(timeout: 4))
        }
    }
    func testScrollingAnchorLeavesViewport() {
        open("Scrolling list"); show(); capture("scroll-before")
        app.scrollViews["tooltip.local-scroll"].swipeUp()
        capture("scroll-after")
        XCTAssertFalse(app.buttons["Close tooltip"].exists)
        app.scrollViews["tooltip.local-scroll"].swipeDown()
        XCTAssertTrue(app.buttons["Close tooltip"].waitForExistence(timeout: 4))
        capture("scroll-returned")
        XCTAssertTrue(app.staticTexts["Impressions: 1 · visible: 1 · closes: 0"].exists)
    }
    func testRemovedAnchorClosesTooltip() {
        open("Remove anchor")
        app.buttons["Remove anchor in 2 seconds"].tap()
        show(); capture("before-removal")
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == NO"), object: app.buttons["Close tooltip"])
        wait(for: [gone], timeout: 5)
        capture("after-removal")
        app.buttons["Restore anchor"].tap()
        // Restoring this SwiftUI branch creates a fresh anchor; signal its readiness.
        show()
        capture("restored-anchor-new-request")
    }
    func testRotationAndReplacement() {
        open("Rotation"); show(); capture("portrait")
        XCUIDevice.shared.orientation = .landscapeRight
        XCTAssertTrue(app.buttons["Close tooltip"].exists)
        capture("landscape")
        app.terminate(); XCUIDevice.shared.orientation = .portrait
        open("Queued second selector"); show(); capture("first-campaign")
        app.buttons["Queue second selector"].tap()
        XCTAssertFalse(app.staticTexts["Queued second selector is now shown"].exists)
        capture("second-selector-waits")
        app.buttons["Close tooltip"].tap()
        XCTAssertTrue(app.staticTexts["Queued second selector is now shown"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.buttons.matching(identifier: "Close tooltip").count, 1)
        capture("replacement-campaign")
    }
    func testSameAnchorReplacesAndBodyTapCloses() {
        open("Same anchor replacement"); show()
        app.buttons["Request replacement on same anchor"].tap()
        XCTAssertTrue(app.staticTexts["Replacement on the same anchor"].waitForExistence(timeout: 4))
        capture("same-anchor-replacement")
        app.terminate()
        open("Tap body")
        app.buttons["Show tooltip"].tap()
        let body = app.staticTexts["Tap this body to close. No interactive elements."]
        XCTAssertTrue(body.waitForExistence(timeout: 4)); capture("body-tap-before")
        body.tap()
        XCTAssertFalse(body.exists); capture("body-tap-after")
    }
    func testDecisionCasesAreVisibleWithoutScrolling() {
        app = XCUIApplication(); app.launchEnvironment = [:]; app.launch()
        app.buttons["Tooltip & anchors"].tap()
        for (id, title) in [("Duplicate selector", "Two anchors · same selector"), ("RTL alignment", "RTL · start/end mirroring"), ("Presentation lock", "Presentation lock · request counts")] {
            XCTAssertTrue(app.buttons[id].isHittable, id)
            XCTAssertEqual(app.buttons[id].label, title)
        }
        capture("featured-decisions")
    }
    func testDuplicateSelectorBindingAndFirstVisibleFallback() {
        open("Duplicate selector")
        XCTAssertTrue(app.otherElements["tooltip.duplicate.first"].exists)
        XCTAssertTrue(app.otherElements["tooltip.duplicate.second"].exists)
        app.buttons["Request shared selector"].tap()
        XCTAssertTrue(app.buttons["Close tooltip"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.staticTexts["tooltip.choose-count"].label, "/choose for this selector: 1")
        let firstPosition = app.buttons["Close tooltip"].frame.midY
        capture("duplicate-first-bound")
        app.switches["Hide first anchor"].coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertFalse(app.buttons["Close tooltip"].exists)
        XCTAssertTrue(app.staticTexts["Impressions: 1 · visible: 1 · closes: 0"].exists)
        capture("duplicate-hidden-no-transfer")
        app.switches["Hide first anchor"].coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["Close tooltip"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.buttons["Close tooltip"].frame.midY, firstPosition, accuracy: 3)
        XCTAssertEqual(app.staticTexts["tooltip.choose-count"].label, "/choose for this selector: 1")
        capture("duplicate-restored-same-binding")
        app.buttons["Close tooltip"].tap()
        app.switches["Hide first anchor"].coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        app.buttons["Request shared selector"].tap()
        XCTAssertTrue(app.buttons["Close tooltip"].waitForExistence(timeout: 4))
        XCTAssertGreaterThan(app.buttons["Close tooltip"].frame.midY, firstPosition + 50)
        XCTAssertEqual(app.staticTexts["tooltip.choose-count"].label, "/choose for this selector: 2")
        capture("duplicate-second-first-visible")
    }
    func testRTLAlignmentMirrorsStartAndEnd() {
        open("RTL alignment"); show(); capture("ltr")
        let ltrX = app.buttons["Close tooltip"].frame.minX
        app.switches["Right-to-left layout"].coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertEqual(app.switches["Right-to-left layout"].value as? String, "1")
        XCTAssertLessThan(app.buttons["Close tooltip"].frame.minX, ltrX - 20); capture("rtl")
        app.switches["Right-to-left layout"].coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.5)).tap()
        XCTAssertEqual(app.switches["Right-to-left layout"].value as? String, "0")
        XCTAssertEqual(app.buttons["Close tooltip"].frame.minX, ltrX, accuracy: 3)
        capture("ltr-restored")
    }
    func testPresentationLockSuppressesChooseUntilUnlock() {
        open("Presentation lock")
        app.switches["Presentation locked"].coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertEqual(app.switches["Presentation locked"].value as? String, "1")
        app.buttons["Request now"].tap(); app.buttons["Request now"].tap()
        XCTAssertFalse(app.buttons["Close tooltip"].exists)
        XCTAssertEqual(app.staticTexts["tooltip.choose-count"].label, "/choose for this selector: 0"); capture("locked-zero-choose")
        app.switches["Presentation locked"].coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["Close tooltip"].waitForExistence(timeout: 4))
        XCTAssertEqual(app.staticTexts["tooltip.choose-count"].label, "/choose for this selector: 1"); capture("unlocked-one-choose")
    }
    func testKeyboardAndBackdrop() {
        open("Keyboard"); show()
        app.textFields["tooltip.local-keyboard"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        app.textFields["tooltip.local-keyboard"].typeText("Typing with the tooltip open")
        capture("keyboard")
        app.terminate()
        open("Escape and backdrop"); show(); capture("backdrop")
        app.buttons["Close tooltip"].tap()
        XCTAssertFalse(app.buttons["Close tooltip"].exists)
    }
}

final class FormAcceptanceTests: XCTestCase {
    private let base = "http://127.0.0.1:18731"
    private var app: XCUIApplication!
    private var run = ""
    override func tearDown() {
        app?.terminate()
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }
    private func request(_ path: String, body: [String: Any]? = nil) throws -> Any {
        let done = expectation(description: "local mock \(path)")
        var result: Result<Any, Error>!
        var request = URLRequest(url: URL(string: base + path)!)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        URLSession.shared.dataTask(with: request) { data, _, error in
            if let error {
                result = .failure(error)
            } else {
                result = Result { try JSONSerialization.jsonObject(with: data!) }
            }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 5)
        let value = try XCTUnwrap(result).get()
        if path == "/records" {
            let attachment = XCTAttachment(
                data: try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
                uniformTypeIdentifier: "public.json")
            attachment.name = "loopback-records-" + run
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        return value
    }
    private func launch(
        _ method: String, host: String, flow: String = "none", landscape: Bool = false, rtl: Bool = false,
        largeText: Bool = false, formExpected: Bool = true
    ) throws {
        app = XCUIApplication()
        app.terminate()
        _ = try request("/control", body: ["reset": true, "offline": flow == "offline"])
        run = UUID().uuidString
        app.launchEnvironment = [
            "GRAVITY_FORM_MOCK_URL": base, "GRAVITY_FORM_RUN": run,
            "GRAVITY_FORM_METHOD": method, "GRAVITY_FORM_HOST": host, "GRAVITY_FORM_FLOW": flow,
        ]
        if rtl {
            app.launchArguments += [
                "-AppleLanguages", "(ar)", "-AppleLocale", "ar", "-AppleTextDirection", "YES",
                "-NSForceRightToLeftWritingDirection", "YES",
            ]
        }
        if largeText {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        XCUIDevice.shared.orientation = landscape ? .landscapeRight : .portrait
        app.launch()
        if formExpected {
            XCTAssertTrue(app.textViews["gravity.form.feedback"].waitForExistence(timeout: 8))
        } else {
            XCTAssertTrue(app.staticTexts["Share your feedback"].waitForExistence(timeout: 8))
        }
    }
    private func fill(_ text: String = " raw\ntext ") {
        let field = app.textViews["gravity.form.feedback"]
        XCTAssertFalse(app.buttons["gravity.form.submit"].isEnabled)
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        let focusedVisible = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                field.isHittable && field.frame.minY >= self.app.frame.minY
                    && field.frame.maxY <= self.app.keyboards.firstMatch.frame.minY + 2
            }, object: nil)
        wait(for: [focusedVisible], timeout: 4)
        XCTAssertTrue(field.isHittable, "focused input must be reachable before any scrolling")
        XCTAssertLessThanOrEqual(field.frame.maxY, app.keyboards.firstMatch.frame.minY + 2)
        screenshot("focused-input-above-keyboard")
        field.typeText(text)
        app.buttons["gravity.form.rating.4"].tap()
        XCTAssertTrue(app.buttons["gravity.form.rating.4"].isSelected)
        let enabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == YES"), object: app.buttons["gravity.form.submit"])
        wait(for: [enabled], timeout: 3)
    }
    private func screenshot(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }
    private func keyboardCase(_ method: String, host: String, landscape: Bool) throws {
        try launch(method, host: host, landscape: landscape)
        fill()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.exists)
        let submit = app.buttons["gravity.form.submit"]
        for _ in 0..<3 where !submit.isHittable { app.scrollViews["gravity.form.scroll"].swipeUp() }
        screenshot("\(host)-\(method)-\(landscape ? "landscape" : "portrait")-keyboard")
        XCTAssertLessThanOrEqual(submit.frame.maxY, keyboard.frame.minY + 2)
        submit.tap()
        XCTAssertTrue(app.staticTexts["Thanks — your feedback was accepted"].waitForExistence(timeout: 4))
        XCTAssertTrue(keyboard.exists, "successful none keeps the IME")
        XCTAssertEqual(app.textViews["gravity.form.feedback"].value as? String, " raw\ntext ")
        app.buttons["gravity.close"].tap()
        let removed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == NO"), object: app.textViews["gravity.form.feedback"])
        wait(for: [removed], timeout: 4)
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        let events = (try request("/records") as! [[String: Any]]).filter { $0["path"] as? String == "/event" }
        XCTAssertEqual(events.count, 1)
        let body = events.first?["body"] as? [String: Any]
        let props = (body?["data"] as? [[String: Any]])?.first?["customProps"] as? [String: String]
        XCTAssertEqual(props?["feedback"], " raw\ntext ")
        XCTAssertEqual(props?["rating"], "4")
    }
    func testUIKitModalPortrait() throws { try keyboardCase("modal", host: "uikit", landscape: false) }
    func testUIKitModalLandscape() throws { try keyboardCase("modal", host: "uikit", landscape: true) }
    func testUIKitSheetPortrait() throws { try keyboardCase("bottom-sheet", host: "uikit", landscape: false) }
    func testUIKitSheetLandscape() throws { try keyboardCase("bottom-sheet", host: "uikit", landscape: true) }
    func testUIKitFullscreenPortrait() throws { try keyboardCase("full-screen", host: "uikit", landscape: false) }
    func testUIKitFullscreenLandscape() throws { try keyboardCase("full-screen", host: "uikit", landscape: true) }
    func testSwiftUIModalPortrait() throws { try keyboardCase("modal", host: "swiftui", landscape: false) }
    func testSwiftUIModalLandscape() throws { try keyboardCase("modal", host: "swiftui", landscape: true) }
    func testSwiftUISheetPortrait() throws { try keyboardCase("bottom-sheet", host: "swiftui", landscape: false) }
    func testSwiftUISheetLandscape() throws { try keyboardCase("bottom-sheet", host: "swiftui", landscape: true) }
    func testSwiftUIFullscreenPortrait() throws { try keyboardCase("full-screen", host: "swiftui", landscape: false) }
    func testSwiftUIFullscreenLandscape() throws { try keyboardCase("full-screen", host: "swiftui", landscape: true) }

    func testFormEffectStepPreservesTextAndClosesOnlyFinalOwner() throws {
        try launch("modal", host: "swiftui", flow: "effect")
        fill("step text")
        app.buttons["gravity.form.submit"].tap()
        XCTAssertTrue(app.staticTexts["Destination form"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.keyboards.firstMatch.exists, "destination never autofocuses")
        XCTAssertEqual(app.textViews["gravity.form.feedback"].value as? String, "step text")
        app.buttons["gravity.form.submit"].tap()
        let removed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == NO"), object: app.textViews["gravity.form.feedback"])
        wait(for: [removed], timeout: 5)
        let records = try request("/records") as! [[String: Any]]
        XCTAssertEqual(records.filter { $0["path"] as? String == "/event" }.count, 2)
        XCTAssertEqual(records.filter { ($0["path"] as? String)?.contains("/close-") == true }.count, 1)
        XCTAssertEqual(records.filter { ($0["path"] as? String)?.contains("/visible-") == true }.count, 1)
        screenshot("shared-form-step-final")
    }

    func testOrdinaryStepPreservesSessionWithoutSourceClose() throws {
        try launch("modal", host: "uikit", flow: "ordinary")
        fill("ordinary")
        app.buttons["Next step"].tap()
        XCTAssertTrue(app.staticTexts["Destination form"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.keyboards.firstMatch.exists, "destination never autofocuses")
        XCTAssertEqual(app.textViews["gravity.form.feedback"].value as? String, "ordinary")
        XCTAssertTrue(app.buttons["gravity.form.rating.4"].isSelected)
        app.buttons["gravity.form.submit"].tap()
        let removed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == NO"), object: app.textViews["gravity.form.feedback"])
        wait(for: [removed], timeout: 5)
        let records = try request("/records") as! [[String: Any]]
        XCTAssertEqual(records.filter { $0["path"] as? String == "/event" }.count, 1)
        XCTAssertEqual(records.filter { ($0["path"] as? String)?.contains("/close-") == true }.count, 1)
        XCTAssertEqual(records.filter { ($0["path"] as? String)?.contains("/visible-") == true }.count, 1)
    }
    func testRotationAndBackgroundPreserveFormState() throws {
        try launch("full-screen", host: "swiftui")
        fill("rotation")
        XCUIDevice.shared.orientation = .landscapeRight
        XCTAssertEqual(app.textViews["gravity.form.feedback"].value as? String, "rotation")
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.textViews["gravity.form.feedback"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textViews["gravity.form.feedback"].value as? String, "rotation")
        XCTAssertTrue(app.buttons["gravity.form.rating.4"].isSelected)
        screenshot("rotation-background-state-retained")
    }
    func testRTLRatingUsesLogicalValues() throws {
        try launch("modal", host: "swiftui", rtl: true)
        let one = app.buttons["gravity.form.rating.1"]
        let five = app.buttons["gravity.form.rating.5"]
        XCTAssertGreaterThan(one.frame.minX, five.frame.minX)
        fill("rtl")
        app.buttons["gravity.form.submit"].tap()
        XCTAssertTrue(app.staticTexts["Thanks — your feedback was accepted"].waitForExistence(timeout: 4))
        screenshot("rtl-form-rating")
    }
    func testAccessibilityLargeTextRemainsScrollable() throws {
        try launch("modal", host: "uikit", landscape: true, largeText: true)
        fill("large")
        let submit = app.buttons["gravity.form.submit"]
        for _ in 0..<4 where !submit.isHittable { app.scrollViews["gravity.form.scroll"].swipeUp() }
        XCTAssertTrue(submit.isHittable)
        XCTAssertLessThanOrEqual(submit.frame.maxY, app.keyboards.firstMatch.frame.minY + 2)
        screenshot("accessibility-text-landscape-form")
        submit.tap()
        XCTAssertTrue(app.staticTexts["Thanks — your feedback was accepted"].waitForExistence(timeout: 4))
    }

    func testRatingOptionSubmitSeesSelectionAndRepeatedTapNeverClearsIt() throws {
        try launch("modal", host: "swiftui", flow: "option")
        let field = app.textViews["gravity.form.feedback"]
        field.tap()
        field.typeText("option")
        let star = app.buttons["gravity.form.rating.4"]
        star.tap()
        XCTAssertTrue(app.staticTexts["Thanks — your feedback was accepted"].waitForExistence(timeout: 5))
        XCTAssertTrue(star.isSelected)
        star.tap()
        XCTAssertTrue(star.isSelected)
        let records = try request("/records") as! [[String: Any]]
        let events = records.filter { $0["path"] as? String == "/event" }
        XCTAssertEqual(events.count, 2)
        for event in events {
            let props =
                ((event["body"] as? [String: Any])?["data"] as? [[String: Any]])?.first?["customProps"]
                as? [String: String]
            XCTAssertEqual(props?["rating"], "4")
            XCTAssertEqual(props?["feedback"], "option")
        }
    }

    func testUnsupportedInlineAndSnackbarHideInputsAndDisableSubmit() throws {
        for method in ["inline", "snackbar"] {
            try launch(method, host: "swiftui", formExpected: false)
            XCTAssertFalse(app.textViews["gravity.form.feedback"].exists)
            XCTAssertFalse(app.buttons["gravity.form.rating.1"].exists)
            XCTAssertFalse(app.buttons["gravity.form.submit"].isEnabled)
            screenshot(method + "-form-controls-disabled")
            let records = try request("/records") as! [[String: Any]]
            XCTAssertFalse(
                records.contains {
                    $0["path"] as? String == "/event" || ($0["path"] as? String)?.contains("/submit-") == true
                })
            app.terminate()
        }
    }
    func testFailedFormStepPreservesKeyboardAndTypedState() throws {
        try launch("modal", host: "swiftui", flow: "failed")
        fill("failed")
        app.buttons["gravity.form.submit"].tap()
        let pending = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == NO"), object: app.buttons["gravity.form.submit"])
        wait(for: [pending], timeout: 3)
        XCTAssertTrue(app.keyboards.firstMatch.exists, "pending preparation retains focused IME")
        _ = try request("/control", body: ["releasePreparation": true])
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == YES"), object: app.buttons["gravity.form.submit"])
        wait(for: [ready], timeout: 4)
        XCTAssertTrue(app.staticTexts["Thanks — your feedback was accepted"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Share your feedback"].exists)
        XCTAssertEqual(app.textViews["gravity.form.feedback"].value as? String, "failed")
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        XCTAssertTrue(app.buttons["gravity.form.submit"].isEnabled)
        screenshot("failed-form-step-retains-keyboard")
    }

    func testOfflineAcceptedFormUsesOriginalFrozenOutboxOwner() throws {
        try launch("modal", host: "uikit", flow: "offline")
        fill("offline raw")
        app.buttons["gravity.form.submit"].tap()
        XCTAssertTrue(app.staticTexts["Thanks — your feedback was accepted"].waitForExistence(timeout: 4))
        app.buttons["gravity.close"].tap()
        XCTAssertTrue(app.buttons["Refresh pending"].waitForExistence(timeout: 4))
        app.buttons["Refresh pending"].tap()
        XCTAssertTrue(app.staticTexts["Pending events: 1"].waitForExistence(timeout: 4))
        app.buttons["Replace user"].tap()
        _ = try request("/control", body: ["offline": false])
        app.buttons["Flush queue"].tap()
        XCTAssertTrue(app.staticTexts["Pending events: 0"].waitForExistence(timeout: 5))
        let records = try request("/records") as! [[String: Any]]
        let attempts = records.filter { $0["path"] as? String == "/event" }.compactMap { $0["body"] as? NSDictionary }
        XCTAssertGreaterThanOrEqual(attempts.count, 2)
        for attempt in attempts { XCTAssertEqual(attempt, attempts.first) }
        XCTAssertEqual(records.filter { ($0["path"] as? String)?.contains("/submit-root") == true }.count, 1)
        screenshot("offline-form-delivered-original-owner")
    }
}

@MainActor final class ItemCardChildTapUITests: XCTestCase {
    func testTextChildTapKeepsSelectedItem() async throws { try await checkChild("text") }
    func testImageChildTapKeepsSelectedItem() async throws { try await checkChild("image") }
    func testButtonChildTapKeepsSelectedItem() async throws { try await checkChild("button") }

    private func checkChild(_ type: String) async throws {
        let server = try RecordingServer(); try await server.start()
        defer { server.stop() }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 160, height: 64)).image { context in
            UIColor.blue.setFill(); context.fill(CGRect(x: 0, y: 0, width: 160, height: 64))
        }.pngData()!
        let action: [String: Any] = ["action": "open_step", "step": 1, "itemId": "wrong", "closeOnClick": false]
        let child: [String: Any] = ["type": type, "text": "label", "src": "image", "onClick": action,
                                   "style": ["size": ["width": 160, "height": 64]]]
        let frame: [String: Any] = ["container": ["style": ["size": ["width": 240, "height": 180]]]]
        let root: [String: Any] = ["contentId": "source", "deliveryMethod": "modal", "contentType": "native",
            "items": [["id": "004", "values": ["label": "Tap " + type, "image": server.url + "/image", "title": "Selected 004"]]],
            "variables": ["frameUI": frame, "elements": [
                ["type": "text", "text": "Item card source"],
                ["type": "items-container", "style": ["size": ["height": 100]], "itemCard": ["template": [
                    "frameUI": ["container": ["style": ["size": ["width": 220, "height": 100]]]], "elements": [child]
                ]]]
            ]], "events": [["type": "open_step", "urls": [server.url + "/tap"]]]]
        let target: [String: Any] = ["contentId": "target", "step": 1, "deliveryMethod": "modal", "contentType": "native",
                                   "variables": ["frameUI": frame, "elements": [["type": "text", "text": "title"]]]]
        let campaign: [String: Any] = ["payload": [["campaignId": "cards", "experienceId": "e", "variationId": "v", "decisionId": "d", "contents": [root, target]]]]
        server.setResponseHandler { request in
            switch request.path {
            case "/visit": return .init(json: ["campaigns": [["campaignId": "cards"]], "user": ["uid": "local", "ses": "session"]])
            case "/choose": return .init(json: ["data": [campaign]])
            case "/image": return .init(json: [:], rawBody: image, headers: ["Content-Type": "image/png"])
            default: return .init(json: [:])
            }
        }
        let app = XCUIApplication()
        app.launchEnvironment = ["GRAVITY_FORM_MOCK_URL": server.url, "GRAVITY_FORM_RUN": UUID().uuidString,
                                 "GRAVITY_FORM_METHOD": "modal", "GRAVITY_FORM_HOST": "swiftui"]
        app.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.staticTexts["Item card source"].waitForExistence(timeout: 8))
        if type == "image" {
            let deadline = Date().addingTimeInterval(5)
            var childImage: XCUIElement?
            repeat {
                childImage = app.images.allElementsBoundByIndex.first { $0.frame.width >= 150 && $0.frame.height >= 60 }
                if childImage == nil { try await Task.sleep(nanoseconds: 50_000_000) }
            } while childImage == nil && Date() < deadline
            try XCTUnwrap(childImage).coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        } else if type == "button" {
            app.buttons["Tap button"].tap()
        } else {
            app.staticTexts["Tap text"].tap()
        }
        XCTAssertTrue(app.staticTexts["Selected 004"].waitForExistence(timeout: 4), "The real child must bind item 004 instead of its template itemId")
        XCTAssertEqual(server.recorded.filter { $0.path == "/tap" }.count, 1)
        XCTAssertEqual(server.recorded.filter { $0.path == "/choose" }.count, 1)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "item-card-" + type; attachment.lifetime = .keepAlways; add(attachment)
    }
}
