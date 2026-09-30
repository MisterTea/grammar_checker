import XCTest

/// End-to-end tests against the real Gemma 4 E2B model. The model must be in
/// the app group container first, and `TEST_RUNNER_GRAMMAR_LIVE=1` must be
/// set (see `ios/scripts/run_e2e.sh`).
final class GrammarCheckerUITests: GrammarUITestCase {
    private static let modelTimeout: TimeInterval = 900
    private static let sample = "Their going to the libary tomorow."

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(ProcessInfo.processInfo.environment["GRAMMAR_LIVE"] == "1", "Live model tests are opt-in")
    }

    func testCorrectionsAppearBeforeStyleFinishes() throws {
        let app = launch(script: nil)
        waitForModel(in: app, timeout: Self.modelTimeout)

        let input = app.textViews["inputText"]
        input.tap()
        selectKeyboard(containing: "English", in: app)
        input.typeText(Self.sample)
        app.buttons["checkButton"].tap()

        let output = app.staticTexts["outputText"]
        XCTAssertTrue(output.waitForExistence(timeout: Self.modelTimeout), "No corrections appeared")
        let early = output.label
        let stillChecking = app.buttons["checkButton"].label == "Checking..."
        attachScreenshot(named: "corrections")

        waitFor(app.buttons["checkButton"], label: "Check Grammar", timeout: Self.modelTimeout)
        attachScreenshot(named: "final")

        print("E2E corrections while checking: \(early)")
        print("E2E final: \(output.label)")
        XCTAssertTrue(stillChecking, "Corrections should show while the style pass runs")
        XCTAssertNotEqual(early, Self.sample)
        // One pass can miss a fix; the keyboard test covers the recheck.
        for text in [early, output.label] {
            XCTAssertTrue(text.hasPrefix("They're going"), "Contraction not fixed: \(text)")
        }
    }

    func testKeyboardAppliesCorrection() throws {
        enableKeyboard()

        // Text XCUITest types while Grammar Keyboard is up never reaches the
        // keyboard's text proxy, so the field starts with the sample instead.
        let app = launch(script: nil, input: Self.sample)
        waitForModel(in: app, timeout: Self.modelTimeout)
        let input = openKeyboard(in: app)

        let status = app.staticTexts["keyboardStatus"]
        for _ in 0..<5 {
            sleep(1)
            tapKey(app.buttons["keyboardCheck"])
            sleep(1)
            let text = status.exists ? status.label : ""
            print("E2E keyboard status: \(text)")
            if text.hasPrefix("Checking") || app.buttons["keyboardApply"].exists { break }
        }
        let apply = app.buttons["keyboardApply"]
        XCTAssertTrue(apply.waitForExistence(timeout: 180), "No suggestion in the keyboard")
        let suggestion = app.staticTexts["keyboardSuggestion"].label
        attachScreenshot(named: "keyboard-suggestion")

        print("E2E field before Apply: \(input.value as? String ?? "")")
        print("E2E keyboard suggestion: \(suggestion)")
        sleep(1)
        tapKey(apply)
        sleep(3)
        attachScreenshot(named: "keyboard-applied")
        print("E2E field after Apply: \(input.value as? String ?? "")")
        XCTAssertEqual(input.value as? String, suggestion)

        // The recheck after Apply can find fixes the first pass missed.
        let deadline = Date().addingTimeInterval(180)
        while !hasAllCorrections(input.value as? String ?? ""), Date() < deadline {
            if apply.waitForExistence(timeout: 10) {
                tapKey(apply)
                sleep(3)
            }
        }
        print("E2E field after rechecks: \(input.value as? String ?? "")")
        assertKeepsCorrections(input.value as? String ?? "")
    }

    private func hasAllCorrections(_ text: String) -> Bool {
        text.hasPrefix("They're going") && ["library", "tomorrow"].allSatisfy(text.contains)
    }

    private func assertKeepsCorrections(_ text: String) {
        XCTAssertTrue(text.hasPrefix("They're going"), "Contraction not fixed: \(text)")
        for fix in ["library", "tomorrow"] {
            XCTAssertTrue(text.contains(fix), "Missing \"\(fix)\": \(text)")
        }
    }
}
