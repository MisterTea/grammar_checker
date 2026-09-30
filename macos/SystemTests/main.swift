// End-to-end tests for the macOS app. Launches GrammarChecker and the
// fixture app, then drives the fixture's fields with Accessibility calls and
// real mouse and keyboard events, checking what the user would see: the
// underlines GrammarChecker reports in its state file, its suggestion card,
// and the fixture's field text.
//
// Usage: grammar-checker-system-tests --app GrammarChecker.app
//          --fixture GrammarCheckerFixture.app --work DIR [--live] [--filter NAME]
import AppKit
import ApplicationServices
import Carbon.HIToolbox

// MARK: - Shared formats

struct Underline: Codable {
    var source: String
    var replacement: String
    var category: String
    var x, y, width, height: Double
    var center: CGPoint { CGPoint(x: x + width / 2, y: y + height / 2) }
}

struct AppState: Codable {
    var underlines: [Underline] = []
    var enabled = false
    var trusted = false
    var modelState = ""
    var sequence = 0
}

struct Script: Codable {
    struct Rule: Codable {
        var pass: String?
        var contains: String
        var edits: [Edit]?
        var error: String?
        var delayMs: Int?
    }
    struct Edit: Codable {
        var source: String
        var replacement: String
        var category: String
        var confidence = 0.99
        var rationale: String
    }
    var rules: [Rule] = []
}

func spelling(_ source: String, _ replacement: String) -> Script.Edit {
    .init(source: source, replacement: replacement, category: "spelling", rationale: "Misspelling")
}
func grammar(_ source: String, _ replacement: String) -> Script.Edit {
    .init(source: source, replacement: replacement, category: "grammar", rationale: "Subject-verb agreement")
}
func style(_ source: String, _ replacement: String) -> Script.Edit {
    .init(source: source, replacement: replacement, category: "style", confidence: 0.95, rationale: "More concise")
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

// MARK: - Accessibility and input helpers

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}

func children(_ element: AXUIElement) -> [AXUIElement] {
    attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

func find(_ element: AXUIElement, depth: Int = 0, where match: (AXUIElement) -> Bool) -> AXUIElement? {
    if match(element) { return element }
    guard depth < 14 else { return nil }
    for child in children(element) {
        if let found = find(child, depth: depth + 1, where: match) { return found }
    }
    return nil
}

func frame(_ element: AXUIElement) -> CGRect? {
    guard let position = attribute(element, kAXPositionAttribute),
          let size = attribute(element, kAXSizeAttribute) else { return nil }
    var point = CGPoint.zero
    var extent = CGSize.zero
    AXValueGetValue(position as! AXValue, .cgPoint, &point)
    AXValueGetValue(size as! AXValue, .cgSize, &extent)
    return CGRect(origin: point, size: extent)
}

func title(_ element: AXUIElement) -> String? { attribute(element, kAXTitleAttribute) as? String }
func role(_ element: AXUIElement) -> String? { attribute(element, kAXRoleAttribute) as? String }

func moveMouse(to target: CGPoint, steps: Int = 12) {
    let start = CGEvent(source: nil)?.location ?? target
    for step in 1...steps {
        let t = CGFloat(step) / CGFloat(steps)
        let point = CGPoint(x: start.x + (target.x - start.x) * t, y: start.y + (target.y - start.y) * t)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(10_000)
    }
}

func click(_ point: CGPoint) {
    moveMouse(to: point)
    usleep(150_000)
    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
            .post(tap: .cghidEventTap)
        usleep(60_000)
    }
}

func pressKey(_ code: Int, flags: CGEventFlags = []) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)
        event?.flags = flags
        event?.post(tap: .cghidEventTap)
        usleep(20_000)
    }
}

func type(_ text: String) {
    for character in text.utf16 {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
            var unit = character
            event?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
            event?.post(tap: .cghidEventTap)
            usleep(15_000)
        }
    }
}

/// Sleeps while running the run loop, which updates `NSRunningApplication`.
func pause(_ seconds: TimeInterval) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

/// Polls `condition` until it returns a value or `timeout` passes.
@discardableResult
func waitFor<T>(_ what: String, timeout: TimeInterval = 10, _ condition: () throws -> T?) throws -> T {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        if let value = try condition() { return value }
        if Date() > deadline { throw Failure("Timed out after \(Int(timeout))s waiting for \(what)") }
        pause(0.1)
    }
}

func expect(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw Failure(message()) }
}

// MARK: - Harness

final class Harness {
    let appURL: URL
    let fixtureURL: URL
    let work: URL
    let live: Bool
    let checkerBundleID = "com.mistertea.grammarchecker.macos"
    let fixtureBundleID = "com.mistertea.grammarchecker.fixture"
    private(set) var checker: NSRunningApplication?
    private(set) var fixture: NSRunningApplication?
    private var scenarioDirectory: URL!
    private var launchCount = 0

    init(appURL: URL, fixtureURL: URL, work: URL, live: Bool) {
        self.appURL = appURL
        self.fixtureURL = fixtureURL
        self.work = work
        self.live = live
    }

    var stateURL: URL { scenarioDirectory.appendingPathComponent("state.json") }
    var scriptURL: URL { scenarioDirectory.appendingPathComponent("script.json") }
    var requestLogURL: URL { scenarioDirectory.appendingPathComponent("requests.log") }

    func begin(_ scenario: String) throws {
        scenarioDirectory = work.appendingPathComponent(scenario)
        try? FileManager.default.removeItem(at: scenarioDirectory)
        try FileManager.default.createDirectory(at: scenarioDirectory, withIntermediateDirectories: true)
    }

    // Apps

    func launchFixture() throws {
        if let fixture, !fixture.isTerminated { return }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: fixtureBundleID) {
            app.forceTerminate()
        }
        fixture = try open(fixtureURL, environment: [:])
        try waitFor("fixture window") { fixtureWindow() }
    }

    func launchChecker(script: Script = Script()) throws {
        try setScript(script)
        var environment = [
            "GRAMMAR_CHECKER_STATE_FILE": stateURL.path,
            "LLVM_PROFILE_FILE": work.appendingPathComponent("coverage/app-%p.profraw").path
        ]
        if !live {
            environment["GRAMMAR_CHECKER_SCRIPT"] = scriptURL.path
            environment["GRAMMAR_CHECKER_SCRIPT_LOG"] = requestLogURL.path
        }
        launchCount += 1
        // A launch that timed out leaves an untracked copy holding the
        // single-instance lock, which would make this copy exit.
        quitChecker()
        let stale = NSWorkspace.shared.runningApplications.filter {
            $0.bundleURL?.standardizedFileURL == appURL.standardizedFileURL
        }
        stale.forEach { $0.forceTerminate() }
        _ = try? waitFor("stale GrammarChecker to exit", timeout: 5) { stale.allSatisfy(\.isTerminated) ? true : nil }
        checker = try open(appURL, environment: environment)
        let state = try waitFor("GrammarChecker to load the model", timeout: live ? 120 : 15) { () -> AppState? in
            guard let state = try? readState(), state.modelState.hasPrefix("Model error") || state.modelState == "GrammarChecker is ready"
            else { return nil }
            return state
        }
        try expect(state.modelState == "GrammarChecker is ready", "Model failed: \(state.modelState)")
        try expect(state.trusted, """
            GrammarChecker is not trusted for Accessibility. Grant it in System Settings › Privacy & Security › \
            Accessibility (the app is signed with the GrammarChecker Local Signing identity, so one grant \
            covers both the installed and test builds).
            """)
    }

    func quitChecker() {
        guard let checker else { return }
        checker.terminate()
        let deadline = Date().addingTimeInterval(8)
        while !checker.isTerminated, Date() < deadline { pause(0.1) }
        if !checker.isTerminated { checker.forceTerminate() }
        self.checker = nil
    }

    func quitAll() {
        quitChecker()
        fixture?.terminate()
        fixture = nil
    }

    private func open(_ url: URL, environment: [String: String]) throws -> NSRunningApplication {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.environment = environment
        configuration.createsNewApplicationInstance = true
        configuration.activates = true
        var result: Result<NSRunningApplication, Error>?
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
            result = app.map { .success($0) } ?? .failure(error ?? Failure("Could not open \(url.path)"))
        }
        let app = try waitFor("\(url.lastPathComponent) to launch") { result }.get()
        try waitFor("\(url.lastPathComponent) to finish launching") { app.isFinishedLaunching ? true : nil }
        return app
    }

    // GrammarChecker state

    func setScript(_ script: Script) throws {
        try JSONEncoder().encode(script).write(to: scriptURL, options: .atomic)
    }

    func readState() throws -> AppState {
        try JSONDecoder().decode(AppState.self, from: Data(contentsOf: stateURL))
    }

    var underlines: [Underline] { (try? readState().underlines) ?? [] }
    var underlinedSources: [String] { underlines.map(\.source).sorted() }

    @discardableResult
    func waitForUnderlines(_ sources: [String], timeout: TimeInterval = 10) throws -> [Underline] {
        try waitFor("underlines \(sources.sorted()) (showing \(underlinedSources))", timeout: timeout) {
            underlinedSources == sources.sorted() ? underlines : nil
        }
    }

    func underline(_ source: String, timeout: TimeInterval = 10) throws -> Underline {
        try waitFor("an underline on \"\(source)\" (showing \(underlinedSources))", timeout: timeout) {
            underlines.first { $0.source == source }
        }
    }

    var requests: [(pass: String, text: String)] {
        let log = (try? String(contentsOf: requestLogURL, encoding: .utf8)) ?? ""
        return log.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            return (parts[0], parts[1].replacingOccurrences(of: "\\n", with: "\n"))
        }
    }

    func requestCount(containing text: String) -> Int {
        requests.filter { $0.text.contains(text) }.count
    }

    func waitForCheck(of text: String, pass: String = "style", count: Int = 1, timeout: TimeInterval = 10) throws {
        try waitFor("a \(pass) check of \"\(text)\"", timeout: timeout) {
            requests.filter { $0.pass == pass && $0.text.contains(text) }.count >= count ? true : nil
        }
        usleep(300_000)
    }

    // Fixture fields

    func fixtureApp() throws -> AXUIElement {
        guard let fixture else { throw Failure("Fixture is not running") }
        return AXUIElementCreateApplication(fixture.processIdentifier)
    }

    func fixtureWindow() -> AXUIElement? {
        guard let app = try? fixtureApp() else { return nil }
        return (attribute(app, kAXWindowsAttribute) as? [AXUIElement])?.first
    }

    func field(_ identifier: String) throws -> AXUIElement {
        let app = try fixtureApp()
        return try waitFor("fixture field \(identifier)") {
            find(app) { (attribute($0, kAXIdentifierAttribute) as? String) == identifier }
        }
    }

    func text(of identifier: String) throws -> String {
        attribute(try field(identifier), kAXValueAttribute) as? String ?? ""
    }

    /// macOS may ignore `activate()` from a background process, so this falls
    /// back to Accessibility's frontmost attribute and then to reopening it.
    func activateFixture() throws {
        func isFrontmost() -> Bool {
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier == fixtureBundleID
        }
        let attempts: [() throws -> Void] = [
            { self.fixture?.activate() },
            { AXUIElementSetAttributeValue(try self.fixtureApp(), kAXFrontmostAttribute as CFString, kCFBooleanTrue) },
            {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                NSWorkspace.shared.openApplication(at: self.fixtureURL, configuration: configuration)
            }
        ]
        for attempt in attempts {
            try attempt()
            if (try? waitFor("fixture to become frontmost", timeout: 3) { isFrontmost() ? true : nil }) != nil {
                return
            }
        }
        throw Failure("Fixture never became frontmost; frontmost is \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nothing")")
    }

    /// Clears every fixture field, then focuses `identifier` and sets its text.
    func focus(_ identifier: String, text: String) throws {
        try activateFixture()
        for other in ["singleLineField", "multiLineField"] {
            AXUIElementSetAttributeValue(try field(other), kAXValueAttribute as CFString, "" as CFTypeRef)
        }
        let element = try field(identifier)
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        try waitFor("\(identifier) to take focus") {
            (attribute(element, kAXFocusedAttribute) as? Bool) == true ? true : nil
        }
        try setText(identifier, text)
    }

    func setText(_ identifier: String, _ text: String) throws {
        let element = try field(identifier)
        AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFTypeRef)
        try waitFor("\(identifier) to contain the new text") { try self.text(of: identifier) == text ? true : nil }
    }

    /// Types at the end of the field. Synthetic keystrokes are dropped while
    /// another process holds Secure Event Input (e.g. the lock screen), so
    /// the text is then inserted through Accessibility one character at a
    /// time, which still arrives as a series of small edits.
    func typeAtEnd(_ identifier: String, _ text: String) throws {
        let element = try field(identifier)
        let before = try self.text(of: identifier)
        if !IsSecureEventInputEnabled() {
            pressKey(kVK_DownArrow, flags: .maskCommand)
            type(text)
            if (try? waitFor("typed text", timeout: 2) { try self.text(of: identifier) == before + text ? true : nil }) != nil {
                return
            }
        }
        print("     note: keyboard input unavailable; inserting through Accessibility")
        for character in text {
            let length = try self.text(of: identifier).utf16.count
            var range = CFRange(location: length, length: 0)
            AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, AXValueCreate(.cfRange, &range)!)
            AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, String(character) as CFTypeRef)
            usleep(60_000)
        }
        try waitFor("inserted text") { try self.text(of: identifier) == before + text ? true : nil }
    }

    func focusOnly(_ identifier: String) throws {
        let element = try field(identifier)
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        try waitFor("\(identifier) to take focus") {
            (attribute(element, kAXFocusedAttribute) as? Bool) == true ? true : nil
        }
    }

    // GrammarChecker UI

    func checkerApp() throws -> AXUIElement {
        guard let checker else { throw Failure("GrammarChecker is not running") }
        return AXUIElementCreateApplication(checker.processIdentifier)
    }

    func cardButton(_ name: String) -> AXUIElement? {
        guard let app = try? checkerApp() else { return nil }
        return find(app) { role($0) == kAXButtonRole as String && title($0) == name }
    }

    func cardLabels() -> [String] {
        guard let app = try? checkerApp() else { return [] }
        var labels: [String] = []
        func collect(_ element: AXUIElement, depth: Int) {
            if role(element) == kAXStaticTextRole as String, let value = attribute(element, kAXValueAttribute) as? String {
                labels.append(value)
            }
            guard depth < 12 else { return }
            children(element).forEach { collect($0, depth: depth + 1) }
        }
        collect(app, depth: 0)
        return labels
    }

    /// Clicks the underlined word and then the card's `button`.
    func clickCard(_ source: String, _ button: String) throws {
        let target = try underline(source)
        click(target.center)
        let element = try waitFor("the suggestion card for \"\(source)\"", timeout: 5) { cardButton(button) }
        guard let buttonFrame = frame(element) else { throw Failure("Card button has no frame") }
        usleep(300_000)
        click(CGPoint(x: buttonFrame.midX, y: buttonFrame.midY))
        try waitFor("the card to close", timeout: 5) { cardButton(button) == nil ? true : nil }
        moveMouse(to: CGPoint(x: target.x, y: target.y + 120))
    }

    func pressMenuItem(_ name: String) throws {
        let app = try checkerApp()
        guard let extras = attribute(app, "AXExtrasMenuBar"),
              let statusItem = children(extras as! AXUIElement).first
        else { throw Failure("GrammarChecker's status item is not in the menu bar") }
        AXUIElementPerformAction(statusItem, kAXPressAction as CFString)
        let item = try waitFor("menu item \"\(name)\"", timeout: 5) {
            find(statusItem) { role($0) == kAXMenuItemRole as String && title($0) == name }
        }
        AXUIElementPerformAction(item, kAXPressAction as CFString)
        usleep(300_000)
    }
}

// MARK: - Scenarios

struct Scenario {
    let name: String
    let live: Bool
    let body: (Harness) throws -> Void

    init(_ name: String, live: Bool = false, _ body: @escaping (Harness) throws -> Void) {
        self.name = name
        self.live = live
        self.body = body
    }
}

let sheGo = "She go to teh store due to the fact that it rained."
let sheGoRules: [Script.Rule] = [
    .init(pass: "corrections", contains: "She go to teh", edits: [grammar("She go", "She goes"), spelling("teh", "the")]),
    .init(pass: "corrections", contains: "She go to the", edits: [grammar("She go", "She goes")]),
    .init(pass: "corrections", contains: "She goes to teh", edits: [spelling("teh", "the")]),
    .init(pass: "style", contains: "due to the fact that", edits: [style("due to the fact that", "because")])
]

let scenarios: [Scenario] = [
    Scenario("corrections_appear_before_style") { h in
        var rules = sheGoRules
        rules[3].delayMs = 2_500
        try h.launchChecker(script: Script(rules: rules))
        try h.focus("singleLineField", text: sheGo)
        let early = try h.waitForUnderlines(["She go", "teh"])
        try expect(early.map(\.category).sorted() == ["grammar", "spelling"], "Unexpected categories \(early)")
        try h.waitForUnderlines(["She go", "teh", "due to the fact that"])
        try expect(h.underlines.first { $0.source == "due to the fact that" }?.category == "style", "Style underline missing")
    },

    Scenario("click_accept_applies_fix_and_rechecks") { h in
        try h.launchChecker(script: Script(rules: sheGoRules))
        try h.focus("singleLineField", text: sheGo)
        try h.waitForUnderlines(["She go", "teh", "due to the fact that"])
        try h.clickCard("teh", "Accept")
        try waitFor("the fix in the field") {
            try h.text(of: "singleLineField") == "She go to the store due to the fact that it rained." ? true : nil
        }
        try h.waitForCheck(of: "She go to the store")
        try h.waitForUnderlines(["She go", "due to the fact that"])
    },

    Scenario("card_shows_the_suggestion") { h in
        try h.launchChecker(script: Script(rules: sheGoRules))
        try h.focus("singleLineField", text: sheGo)
        click(try h.underline("She go").center)
        try waitFor("card labels", timeout: 5) {
            let labels = h.cardLabels()
            return labels.contains("Grammar") && labels.contains("She go  →  She goes")
                && labels.contains("Subject-verb agreement") ? true : nil
        }
        click(CGPoint(x: 5, y: 400))
        try waitFor("the card to close on an outside click", timeout: 5) { h.cardButton("Accept") == nil ? true : nil }
    },

    Scenario("hover_opens_card_and_dismiss_persists") { h in
        try h.launchChecker(script: Script(rules: sheGoRules))
        try h.focus("singleLineField", text: sheGo)
        let target = try h.underline("She go")
        moveMouse(to: target.center)
        let dismiss = try waitFor("a hover card", timeout: 4) { h.cardButton("Dismiss") }
        guard let frame = frame(dismiss) else { throw Failure("Dismiss has no frame") }
        click(CGPoint(x: frame.midX, y: frame.midY))
        try h.waitForUnderlines(["teh", "due to the fact that"])
        try expect(try h.text(of: "singleLineField") == sheGo, "Dismiss changed the text")

        try h.setText("singleLineField", sheGo + " Really.")
        try h.waitForCheck(of: "Really.")
        try h.waitForUnderlines(["teh", "due to the fact that"])
    },

    Scenario("recheck_after_apply_finds_missed_error") { h in
        try h.launchChecker(script: Script(rules: [
            .init(pass: "corrections", contains: "recieve teh", edits: [spelling("teh", "the")]),
            .init(pass: "corrections", contains: "recieve the", edits: [spelling("recieve", "receive")])
        ]))
        try h.focus("singleLineField", text: "I recieve teh mail daily.")
        try h.waitForUnderlines(["teh"])
        try h.clickCard("teh", "Accept")
        try h.waitForUnderlines(["recieve"])
        try h.clickCard("recieve", "Accept")
        try waitFor("both fixes") { try h.text(of: "singleLineField") == "I receive the mail daily." ? true : nil }
        try h.waitForCheck(of: "I receive the mail daily.")
        try h.waitForUnderlines([])
    },

    Scenario("typing_keeps_untouched_underlines") { h in
        var rules = sheGoRules
        for index in rules.indices { rules[index].delayMs = 1_500 }
        try h.launchChecker(script: Script(rules: rules))
        try h.focus("singleLineField", text: sheGo)
        try h.waitForUnderlines(["She go", "teh", "due to the fact that"], timeout: 15)

        try h.typeAtEnd("singleLineField", " Yes")
        pause(0.3)
        try expect(h.underlinedSources == ["She go", "due to the fact that", "teh"],
                   "Typing elsewhere dropped underlines: \(h.underlinedSources)")

        let edited = try h.text(of: "singleLineField").replacingOccurrences(of: "teh", with: "tehh")
        try h.setText("singleLineField", edited)
        try h.waitForUnderlines(["She go", "due to the fact that"], timeout: 3)
    },

    Scenario("multi_line_text_view") { h in
        try h.launchChecker(script: Script(rules: [
            .init(pass: "corrections", contains: "teh report", edits: [spelling("teh", "the")]),
            .init(pass: "style", contains: "Due to the fact that", edits: [style("Due to the fact that", "Because")])
        ]))
        let text = "Due to the fact that teh report is long,\nit is hard to read."
        try h.focus("multiLineField", text: text)
        try h.waitForUnderlines(["Due to the fact that", "teh"])
        try h.clickCard("Due to the fact that", "Accept")
        try waitFor("the style fix") {
            try h.text(of: "multiLineField") == "Because teh report is long,\nit is hard to read." ? true : nil
        }
        try h.waitForUnderlines(["teh"])
    },

    Scenario("secure_fields_are_never_read") { h in
        try h.launchChecker(script: Script(rules: sheGoRules))
        try h.activateFixture()
        try h.focusOnly("secureField")
        pause(3.0)
        try expect(h.requests.isEmpty, "The secure field was sent to the model: \(h.requests.map(\.text))")
        try expect(h.underlines.isEmpty, "Secure field was underlined")
    },

    Scenario("oversized_fields_are_skipped") { h in
        try h.launchChecker(script: Script(rules: sheGoRules))
        try h.focus("multiLineField", text: String(repeating: sheGo + " ", count: 160))
        pause(3.0)
        try expect(h.requests.isEmpty, "Oversized text was checked")
    },

    Scenario("focus_and_app_switches_hide_underlines") { h in
        try h.launchChecker(script: Script(rules: sheGoRules))
        try h.focus("singleLineField", text: sheGo)
        try h.waitForUnderlines(["She go", "teh", "due to the fact that"])
        let checks = h.requests.count

        try h.focusOnly("multiLineField")
        try h.waitForUnderlines([])
        try h.focusOnly("singleLineField")
        try h.waitForUnderlines(["She go", "teh", "due to the fact that"])
        try expect(h.requests.count == checks, "Refocusing the same text should reuse cached results")

        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
        try h.waitForUnderlines([])
        try h.activateFixture()
        try h.waitForUnderlines(["She go", "teh", "due to the fact that"])
    },

    Scenario("turning_off_and_on_from_the_menu") { h in
        try h.launchChecker(script: Script(rules: sheGoRules))
        try h.focus("singleLineField", text: sheGo)
        try h.waitForUnderlines(["She go", "teh", "due to the fact that"])

        try h.pressMenuItem("Turn GrammarChecker Off")
        let off = try waitFor("checking to turn off") { () -> AppState? in
            let state = try? h.readState()
            return state?.enabled == false && state?.modelState == "GrammarChecker is off" ? state : nil
        }
        try expect(off.underlines.isEmpty, "Underlines stayed after turning off")
        let checks = h.requests.count
        try h.activateFixture()
        try h.setText("singleLineField", sheGo + " More.")
        pause(2.5)
        try expect(h.requests.count == checks, "Text was checked while off")

        try h.pressMenuItem("Turn GrammarChecker On")
        try waitFor("the model to reload") { (try? h.readState())?.modelState == "GrammarChecker is ready" ? true : nil }
        try h.activateFixture()
        try h.waitForUnderlines(["She go", "teh", "due to the fact that"])
    },

    Scenario("turning_an_app_off_from_the_card_gear") { h in
        try h.launchChecker(script: Script(rules: sheGoRules))
        try h.focus("singleLineField", text: sheGo)
        try h.waitForUnderlines(["She go", "teh", "due to the fact that"])

        click(try h.underline("She go").center)
        let gear = try waitFor("the card's gear", timeout: 5) { () -> AXUIElement? in
            guard let app = try? h.checkerApp() else { return nil }
            return find(app) {
                role($0) == kAXButtonRole as String
                    && attribute($0, kAXDescriptionAttribute) as? String == "Settings"
            }
        }
        guard let gearFrame = frame(gear) else { throw Failure("The gear has no frame") }
        usleep(300_000)
        click(CGPoint(x: gearFrame.midX, y: gearFrame.midY))
        let turnOff = try waitFor("the gear menu", timeout: 5) { () -> AXUIElement? in
            guard let app = try? h.checkerApp() else { return nil }
            return find(app) {
                role($0) == kAXMenuItemRole as String && (title($0)?.hasPrefix("Turn Off in ") ?? false)
            }
        }
        AXUIElementPerformAction(turnOff, kAXPressAction as CFString)
        try h.waitForUnderlines([])
        let checks = h.requests.count
        try h.activateFixture()
        try h.setText("singleLineField", sheGo + " More.")
        pause(2.5)
        try expect(h.requests.count == checks, "Text was checked in a turned-off app")

        try h.pressMenuItem("Settings…")
        let turnOn = try waitFor("the app in the settings list", timeout: 5) { () -> AXUIElement? in
            guard let app = try? h.checkerApp() else { return nil }
            return find(app) { role($0) == kAXButtonRole as String && title($0) == "Turn On" }
        }
        AXUIElementPerformAction(turnOn, kAXPressAction as CFString)
        try h.activateFixture()
        try h.waitForCheck(of: "More.")
        try h.waitForUnderlines(["She go", "teh", "due to the fact that"])
    },

    Scenario("failed_check_recovers_on_the_next_edit") { h in
        try h.launchChecker(script: Script(rules: [.init(contains: "She go", error: "scripted failure")]))
        try h.focus("singleLineField", text: sheGo)
        try waitFor("the failing check") { h.requests.isEmpty ? nil : true }
        pause(1.5)
        try expect(h.underlines.isEmpty, "A failed check drew underlines")

        try h.setScript(Script(rules: sheGoRules))
        try h.setText("singleLineField", sheGo + " Again.")
        try h.waitForUnderlines(["She go", "teh", "due to the fact that"])
    },

    // Live-model scenarios use the downloaded Gemma model, so they assert
    // only what any reasonable model output satisfies.
    Scenario("live_corrections_can_be_accepted", live: true) { h in
        try h.launchChecker()
        try h.focus("singleLineField", text: "She go to teh store yesterday.")
        _ = try h.underline("teh", timeout: 60)
        try h.clickCard("teh", "Accept")
        try waitFor("the spelling fix") { try h.text(of: "singleLineField").contains("the store") ? true : nil }
    },

    Scenario("live_rechecks_until_clean", live: true) { h in
        try h.launchChecker()
        try h.focus("singleLineField", text: "I recieve teh mail tomorow.")
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            let text = try h.text(of: "singleLineField")
            if text.contains("receive"), text.contains("the mail"), text.contains("tomorrow") { return }
            if let next = h.underlines.first(where: { $0.category != "style" }) {
                try h.clickCard(next.source, "Accept")
            } else {
                usleep(500_000)
            }
        }
        throw Failure("Not all fixes applied: \(try h.text(of: "singleLineField"))")
    },

    Scenario("live_clean_text_has_no_corrections", live: true) { h in
        try h.launchChecker()
        try h.focus("singleLineField", text: "The report is clear and complete.")
        pause(10)
        try expect(h.underlines.allSatisfy { $0.category == "style" }, "Clean text got corrections: \(h.underlinedSources)")
    }
]

// MARK: - Runner

func argument(_ name: String) -> String? {
    guard let index = CommandLine.arguments.firstIndex(of: name), index + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[index + 1]
}

guard AXIsProcessTrusted() else {
    print("This process is not trusted for Accessibility. Grant it to the terminal running the tests.")
    exit(2)
}
guard let app = argument("--app"), let fixturePath = argument("--fixture"), let workPath = argument("--work") else {
    print("usage: --app GrammarChecker.app --fixture GrammarCheckerFixture.app --work DIR [--live] [--filter NAME]")
    exit(2)
}
let live = CommandLine.arguments.contains("--live")
let filter = argument("--filter")
let work = URL(fileURLWithPath: workPath)
try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
let harness = Harness(appURL: URL(fileURLWithPath: app), fixtureURL: URL(fileURLWithPath: fixturePath), work: work, live: live)

let selected = scenarios.filter { $0.live == live && (filter.map($0.name.contains) ?? true) }
var results: [(name: String, seconds: Double, failure: String?)] = []
for scenario in selected {
    let started = Date()
    var failure: String?
    do {
        try harness.begin(scenario.name)
        try harness.launchFixture()
        try scenario.body(harness)
    } catch {
        failure = "\(error)"
    }
    harness.quitChecker()
    let seconds = Date().timeIntervalSince(started)
    results.append((scenario.name, seconds, failure))
    print(String(format: "%@ %@ (%.1fs)%@", failure == nil ? "PASS" : "FAIL", scenario.name, seconds,
                 failure.map { "\n     \($0)" } ?? ""))
    fflush(stdout)
}
harness.quitAll()

func xmlEscape(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
}
let failures = results.filter { $0.failure != nil }.count
let cases = results.map { result in
    let body = result.failure.map { "<failure message=\"\(xmlEscape($0))\"/>" } ?? ""
    return "  <testcase classname=\"macos.system\" name=\"\(result.name)\" time=\"\(result.seconds)\">\(body)</testcase>"
}
let junit = """
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="macos-system\(live ? "-live" : "")" tests="\(results.count)" failures="\(failures)">
\(cases.joined(separator: "\n"))
</testsuite>
"""
try? junit.write(to: work.appendingPathComponent("junit.xml"), atomically: true, encoding: .utf8)
print("\(results.count - failures)/\(results.count) scenarios passed")
exit(failures == 0 && !results.isEmpty ? 0 : 1)
