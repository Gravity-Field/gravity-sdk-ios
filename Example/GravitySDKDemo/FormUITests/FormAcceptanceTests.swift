import XCTest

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
