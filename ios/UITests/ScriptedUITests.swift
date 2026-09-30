import XCTest

/// Feature tests against the scripted checker: deterministic and fast, so
/// they assert exact text.
final class ScriptedUITests: GrammarUITestCase {
    private static let recieve = "I recieve teh mail due to the fact that it rained."
    private static let rules: [Script.Rule] = [
        .init(pass: "corrections", contains: "recieve teh", edits: [.init(source: "teh", replacement: "the")]),
        .init(pass: "corrections", contains: "recieve the", edits: [.init(source: "recieve", replacement: "receive")]),
        .init(pass: "style", contains: "due to the fact that", edits: [
            .init(source: "due to the fact that", replacement: "because", category: "style",
                  confidence: 0.95, rationale: "More concise")
        ])
    ]

    func testHostAppShowsCorrectionsBeforeStyle() {
        var rules = Self.rules
        rules[2].delayMs = 3_000
        let app = launch(script: Script(rules: rules), input: Self.recieve)
        waitForModel(in: app, timeout: 20)
        app.buttons["checkButton"].tap()
        let output = app.staticTexts["outputText"]
        waitFor(output, label: "I recieve the mail due to the fact that it rained.", timeout: 5)
        XCTAssertEqual(app.buttons["checkButton"].label, "Checking...")
        waitFor(output, label: "I recieve the mail because it rained.", timeout: 10)
        waitFor(app.buttons["checkButton"], label: "Check Grammar")
    }

    func testHostAppReportsCheckErrors() {
        let app = launch(script: Script(rules: [.init(contains: "recieve", error: "scripted failure")]),
                         input: Self.recieve)
        waitForModel(in: app, timeout: 20)
        app.buttons["checkButton"].tap()
        waitFor(app.staticTexts["errorText"], label: "scripted failure")
        XCTAssertFalse(app.staticTexts["outputText"].exists)
    }

    func testHostAppReportsModelErrors() {
        let app = launch(script: Script(loadError: "scripted load failure"))
        waitFor(app.staticTexts["status"], label: "Model error")
        waitFor(app.staticTexts["errorText"], label: "scripted load failure")
    }

    func testCheckButtonNeedsText() {
        let app = launch(script: Script())
        waitForModel(in: app, timeout: 20)
        XCTAssertFalse(app.buttons["checkButton"].isEnabled)
    }

    func testKeyboardAppliesFixesAndRechecks() {
        enableKeyboard()
        let app = launch(script: Script(rules: Self.rules), input: Self.recieve)
        waitForModel(in: app, timeout: 20)
        let input = openKeyboard(in: app)
        let suggestion = app.staticTexts["keyboardSuggestion"]
        let status = app.staticTexts["keyboardStatus"]
        let apply = app.buttons["keyboardApply"]

        tapKey(app.buttons["keyboardCheck"])
        waitFor(suggestion, label: "I recieve the mail because it rained.")
        waitFor(status, label: "Suggestion")
        attachScreenshot(named: "first-suggestion")
        tapKey(apply)
        waitFor(suggestion, label: "I receive the mail because it rained.",
                timeout: 30)
        XCTAssertEqual(input.value as? String, "I recieve the mail because it rained.")

        tapKey(apply)
        waitFor(status, label: "No changes", timeout: 30)
        XCTAssertEqual(input.value as? String, "I receive the mail because it rained.")
        XCTAssertFalse(apply.isHittable)
    }

    func testKeyboardShowsCorrectionsWhileStyleRuns() {
        enableKeyboard()
        var rules = Self.rules
        // Long enough for slow CI simulators to read the in-between state.
        rules[2].delayMs = 10_000
        let app = launch(script: Script(rules: rules), input: Self.recieve)
        waitForModel(in: app, timeout: 20)
        _ = openKeyboard(in: app)
        tapKey(app.buttons["keyboardCheck"])
        waitFor(app.staticTexts["keyboardStatus"], label: "Checking style...", timeout: 5)
        XCTAssertEqual(app.staticTexts["keyboardSuggestion"].label, "I recieve the mail due to the fact that it rained.")
        waitFor(app.staticTexts["keyboardSuggestion"], label: "I recieve the mail because it rained.", timeout: 20)
    }

    func testKeyboardDismissKeepsEditsHidden() {
        enableKeyboard()
        let app = launch(script: Script(rules: Self.rules), input: Self.recieve)
        waitForModel(in: app, timeout: 20)
        let input = openKeyboard(in: app)
        tapKey(app.buttons["keyboardCheck"])
        waitFor(app.staticTexts["keyboardStatus"], label: "Suggestion")
        tapKey(app.buttons["keyboardDismiss"])
        waitFor(app.staticTexts["keyboardStatus"], label: "Idle")
        tapKey(app.buttons["keyboardCheck"])
        waitFor(app.staticTexts["keyboardStatus"], label: "No changes")
        XCTAssertEqual(input.value as? String, Self.recieve)
    }

    func testKeyboardReportsCleanText() {
        enableKeyboard()
        let app = launch(script: Script(rules: Self.rules), input: "All good here.")
        waitForModel(in: app, timeout: 20)
        _ = openKeyboard(in: app)
        tapKey(app.buttons["keyboardCheck"])
        waitFor(app.staticTexts["keyboardStatus"], label: "No changes")
    }
}
