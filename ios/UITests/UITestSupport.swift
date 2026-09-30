import XCTest

/// Canned model replies, matching `ScriptedGrammarChecker.Script`.
struct Script: Encodable {
    struct Rule: Encodable {
        var pass: String?
        var contains: String
        var edits: [Edit]?
        var error: String?
        var delayMs: Int?
    }
    struct Edit: Encodable {
        var source: String
        var replacement: String
        var category = "spelling"
        var confidence = 0.99
        var rationale = "Misspelling"
    }
    var rules: [Rule] = []
    var loadDelayMs: Int?
    var loadError: String?

    var json: String { String(decoding: try! JSONEncoder().encode(self), as: UTF8.self) }
}

class GrammarUITestCase: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    /// Launches the app, with the scripted checker unless `script` is nil.
    func launch(script: Script?, input: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        if let script { app.launchEnvironment["E2E_SCRIPT"] = script.json }
        if let input { app.launchEnvironment["E2E_INPUT_TEXT"] = input }
        app.launch()
        return app
    }

    func waitForModel(in app: XCUIApplication, timeout: TimeInterval = 900) {
        let ready = NSPredicate(format: "label == %@", "Model ready")
        expectation(for: ready, evaluatedWith: app.staticTexts["status"])
        waitForExpectations(timeout: timeout)
    }

    func waitFor(
        _ element: XCUIElement,
        label: String,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let matches = NSPredicate(format: "label == %@", label)
        let expectation = XCTNSPredicateExpectation(predicate: matches, object: element)
        let result = XCTWaiter().wait(for: [expectation], timeout: timeout)
        XCTAssertEqual(result, .completed,
                       "Expected \"\(label)\", found \"\(element.exists ? element.label : "<missing>")\"",
                       file: file, line: line)
    }

    /// Adds Grammar Keyboard with full access in Settings, once per simulator.
    func enableKeyboard() {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.terminate()
        settings.launch()
        tap(settings.staticTexts["General"])
        tap(settings.staticTexts["Keyboard"])
        tap(settings.cells["KEYBOARDS"])
        let ours = label(containing: "Grammar Keyboard", in: settings)
        if !ours.waitForExistence(timeout: 3) {
            tap(settings.cells["AddNewKeyboard"])
            tap(label(containing: "GrammarChecker", in: settings))
            if !ours.waitForExistence(timeout: 3) {
                tap(label(containing: "Grammar Keyboard", in: settings))
            }
        }
        tap(ours)
        let fullAccess = settings.switches.firstMatch
        if fullAccess.waitForExistence(timeout: 5), fullAccess.value as? String != "1" {
            // The row, not the switch, receives a plain tap.
            fullAccess.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            let allow = settings.alerts.buttons["Allow"]
            if allow.waitForExistence(timeout: 5) { allow.tap() }
        }
        XCTAssertEqual(fullAccess.value as? String, "1", "Full access is off")
        attachScreenshot(named: "keyboard-settings")
        settings.terminate()
    }

    func label(containing text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    func tap(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "Missing \(element)", file: file, line: line)
        element.tap()
    }

    /// Picks a keyboard from the globe key's menu.
    func selectKeyboard(containing name: String, in app: XCUIApplication) {
        let globe = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR identifier == %@", "Next keyboard", "Next keyboard"))
            .firstMatch
        guard globe.waitForExistence(timeout: 15) else {
            print("E2E no globe for \(name)")
            return
        }
        sleep(1)
        globe.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 1.5)
        let item = label(containing: name, in: app)
        if item.waitForExistence(timeout: 3) {
            item.tap()
        } else {
            print("E2E no \(name) in keyboard menu")
        }
    }

    /// Picks Grammar Keyboard from the globe key's menu, else cycles keyboards.
    func switchToGrammarKeyboard(in app: XCUIApplication) {
        let check = app.buttons["keyboardCheck"]
        if check.waitForExistence(timeout: 3) { return }
        selectKeyboard(containing: "Grammar Keyboard", in: app)
        for _ in 0..<4 where !check.waitForExistence(timeout: 5) {
            let next = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@ OR identifier == %@", "Next keyboard", "Next keyboard"))
                .firstMatch
            guard next.exists else { break }
            tapKey(next)
        }
        attachScreenshot(named: "keyboard-active")
        XCTAssertTrue(check.exists, "Grammar Keyboard is not active")
    }

    /// Opens Grammar Keyboard on the input field.
    func openKeyboard(in app: XCUIApplication) -> XCUIElement {
        let input = app.textViews["inputText"]
        input.tap()
        switchToGrammarKeyboard(in: app)
        return input
    }

    /// Keyboard extension views reject XCUITest's scroll-to-visible.
    func tapKey(_ element: XCUIElement) {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    func attachScreenshot(named name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
