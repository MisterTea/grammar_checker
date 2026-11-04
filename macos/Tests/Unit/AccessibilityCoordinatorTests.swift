import XCTest
@testable import GrammarChecker

@MainActor
final class AccessibilityCoordinatorTests: XCTestCase {
    private var runtime: ClosureRuntime!
    private var manager: ModelManager!
    private var directory: URL!
    private var environment: FakeAccessibilityEnvironment!
    private var overlay: FakeOverlay!
    private var field: FakeField!
    private var coordinator: AccessibilityCoordinator!
    private var disabled: DisabledApplications!
    private var suiteName: String!
    private var spellChecker: ClosureSpellChecker!

    private static let corrections: [(String, String, String, Double, String)] = [
        ("go", "goes", "grammar", 0.99, "Subject-verb agreement"),
        ("teh", "the", "spelling", 0.99, "Misspelling")
    ]
    private static let style: [(String, String, String, Double, String)] = [
        ("due to the fact that", "because", "style", 0.95, "More concise")
    ]

    override func setUp() async throws {
        runtime = ClosureRuntime()
        runtime.respond = { request in
            let edits: [(String, String, String, Double, String)]
            switch request.pass {
            case .grammar: edits = Self.corrections.filter { $0.2 == "grammar" }
            case .spelling: edits = Self.corrections.filter { $0.2 == "spelling" }
            case .style: edits = Self.style
            case .punctuation: edits = []
            }
            return editsJSON(edits.filter { request.text.contains($0.0) }.map {
                (source: $0.0, replacement: $0.1, category: $0.2, confidence: $0.3, rationale: $0.4)
            })
        }
        (manager, directory) = try makeModelManager(runtime: runtime)
        environment = FakeAccessibilityEnvironment()
        overlay = FakeOverlay()
        field = FakeField("She go to teh store.")
        environment.fields[42] = field
        var timing = AccessibilityCoordinator.Timing()
        timing.pollInterval = 3_600
        timing.checkDelay = .zero
        timing.valueCoalesceDelay = 0.02
        timing.fullReadInterval = 0.3
        suiteName = "GrammarCheckerCoordinatorTests-\(UUID().uuidString)"
        disabled = DisabledApplications(defaults: UserDefaults(suiteName: suiteName)!)
        spellChecker = ClosureSpellChecker()
        spellChecker.respond = { text, _ in
            let range = (text as NSString).range(
                of: "teh",
                options: .caseInsensitive
            )
            guard range.location != NSNotFound else { return [] }
            let source = (text as NSString).substring(with: range)
            let replacement = source.first?.isUppercase == true ? "The" : "the"
            return [
                WritingSuggestion(
                    start: range.location,
                    length: range.length,
                    source: source,
                    replacement: replacement,
                    category: .spelling,
                    confidence: 1,
                    rationale: "Misspelling"
                )
            ]
        }
        coordinator = AccessibilityCoordinator(
            modelManager: manager,
            overlay: overlay,
            environment: environment,
            disabledApplications: disabled,
            spellChecker: spellChecker,
            timing: timing
        )
    }

    override func tearDown() async throws {
        coordinator?.stop()
        if let suiteName { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func startReady() async {
        await manager.prepare()
        XCTAssertEqual(manager.state, .ready)
        coordinator.start()
        await settle()
    }

    private func settle() async {
        await coordinator.checkTask?.value
    }

    private var checkedTexts: [String] { runtime.requests.map(\.text) }

    func testNativeSpellingAppearsBeforeModelIsReady() async {
        XCTAssertNotEqual(manager.state, .ready)
        coordinator.start()
        await settle()
        XCTAssertEqual(overlay.sources, ["teh"])
        XCTAssertTrue(runtime.requests.isEmpty)
    }

    func testChecksFocusedFieldAndDrawsEachSuggestionAtItsBounds() async {
        await startReady()
        XCTAssertEqual(overlay.sources, ["go", "teh"])
        XCTAssertEqual(overlay.shown.map(\.1), [
            field.bounds(for: NSRange(location: 4, length: 2))!,
            field.bounds(for: NSRange(location: 10, length: 3))!
        ])
        XCTAssertEqual(
            Set(runtime.requests.map(\.pass)),
            Set(SuggestionPass.correctionModelPasses + [.style])
        )
        XCTAssertEqual(environment.observedApplication, 42)
        XCTAssertEqual(environment.observedFields.count, 1)
    }

    func testCorrectionsAppearBeforeTheStylePassFinishes() async {
        field.text = "She go home due to the fact that it rained."
        var shownDuringStylePass: [String]?
        let respond = runtime.respond
        runtime.respond = { [unowned self] request in
            if request.pass == .style {
                try await Task.sleep(for: .milliseconds(40))
                shownDuringStylePass = self.overlay.sources
            }
            return try await respond(request)
        }
        await startReady()
        XCTAssertEqual(shownDuringStylePass, ["go"])
        XCTAssertEqual(overlay.sources, ["go", "due to the fact that"])
    }

    func testIgnoresUnsupportedEmptyAndOversizedFields() async {
        await manager.prepare()
        let unsupported = FakeField("She go home.")
        unsupported.isSupportedEditable = false
        let oversized = FakeField("She go home.")
        oversized.characterCountOverride = SuggestionEngine.maxTextLength + 1
        let emptyWebEditor = FakeField("\u{FEFF}\n")
        let cases: [TextFieldElement?] = [unsupported, FakeField("   \n "), emptyWebEditor, FakeField(nil), oversized, nil]
        coordinator.start()
        for candidate in cases {
            environment.fields[42] = candidate
            environment.send(.focusChanged)
            await settle()
            XCTAssertEqual(
                coordinator.lastDiagnostic,
                "frontmost app has no supported focused editable field"
            )
        }
        XCTAssertTrue(runtime.requests.map(\.text).allSatisfy { $0 == "She go to teh store." })
        XCTAssertTrue(overlay.shown.isEmpty)
    }

    func testWaitsForTheModelAndChecksOnceReady() async {
        coordinator.start()
        await settle()
        XCTAssertTrue(runtime.requests.isEmpty)
        XCTAssertEqual(overlay.sources, ["teh"])

        await manager.prepare()
        environment.send(.focusChanged)
        await settle()
        XCTAssertEqual(overlay.sources, ["go", "teh"])
    }

    func testDoesNothingWithoutAccessibilityPermission() async {
        await manager.prepare()
        environment.isTrusted = false
        coordinator.start()
        coordinator.poll()
        await settle()
        XCTAssertTrue(runtime.requests.isEmpty)
        XCTAssertEqual(coordinator.lastDiagnostic, "waiting for Accessibility permission")
        XCTAssertNil(environment.observedApplication)
    }

    func testClearsWhenThisAppIsFrontmost() async {
        await startReady()
        environment.frontmostApplication = nil
        environment.send(.focusChanged)
        XCTAssertTrue(overlay.shown.isEmpty)
        environment.send(.applicationActivated)
        XCTAssertTrue(overlay.shown.isEmpty)
    }

    func testAcceptReplacesTheSelectionAndRechecks() async {
        await startReady()
        overlay.accept("teh")
        XCTAssertEqual(field.text, "She go to the store.")
        XCTAssertEqual(field.setTextCalls, 0)
        XCTAssertTrue(coordinator.recentDiagnostics.contains("accepted suggestion via selected text"))
        XCTAssertEqual(overlay.sources, ["go"], "Untouched suggestions stay while the recheck runs")
        await settle()
        XCTAssertEqual(checkedTexts.last, "She go to the store.")
        XCTAssertEqual(overlay.sources, ["go"])
    }

    func testAcceptFallsBackToReplacingTheValue() async {
        await startReady()
        field.selectionLies = true
        overlay.accept("teh")
        XCTAssertEqual(field.text, "She go to the store.")
        XCTAssertEqual(field.caretLocation, 13)
        XCTAssertTrue(coordinator.recentDiagnostics.contains("accepted suggestion via value replacement"))
    }

    func testAcceptReportsAFieldThatRejectsTheReplacement() async {
        await startReady()
        field.acceptsSelectionReplace = false
        field.acceptsSetText = false
        overlay.accept("teh")
        XCTAssertEqual(field.text, "She go to teh store.")
        XCTAssertTrue(coordinator.recentDiagnostics.contains("accept failed: the focused field rejected the replacement"))
    }

    func testAcceptTypesIntoWebEditorsWithoutAccessibilityWrites() async {
        await startReady()
        field.isWebContent = true
        overlay.accept("teh")
        XCTAssertEqual(field.typed.map(\.0), [NSRange(location: 10, length: 3)])
        XCTAssertEqual(field.typed.map(\.1), ["the"])
        XCTAssertEqual(field.replaceSelectionCalls, 0)
        XCTAssertEqual(field.setTextCalls, 0)
        XCTAssertTrue(coordinator.recentDiagnostics.contains("accepted suggestion via typed input"))
        XCTAssertEqual(overlay.sources, ["go"], "The accepted suggestion leaves before the keystrokes land")

        field.deliverTyping()
        environment.send(.valueChanged)
        try? await Task.sleep(for: .milliseconds(80))
        await settle()
        XCTAssertEqual(checkedTexts.last, "She go to the store.")
        XCTAssertEqual(overlay.sources, ["go"])
    }

    func testWebEditorThatRefusesTypingIsNotOverwritten() async {
        await startReady()
        field.isWebContent = true
        field.acceptsTyping = false
        overlay.accept("teh")
        XCTAssertEqual(field.text, "She go to teh store.")
        XCTAssertEqual(field.setTextCalls, 0)
        XCTAssertEqual(coordinator.lastDiagnostic, "accept failed: the focused field rejected the replacement")
    }

    func testDisabledApplicationsAreNotCheckedUntilTurnedBackOn() async {
        await startReady()
        XCTAssertEqual(overlay.sources, ["go", "teh"])
        let checks = runtime.requests.count

        disabled.disable(TargetApplication(bundleID: "com.example.writer", name: "Writer"))
        XCTAssertTrue(overlay.shown.isEmpty, "Turning an app off clears its suggestions")
        XCTAssertEqual(coordinator.lastDiagnostic, "checking is turned off for this application")
        field.text = "She go to teh store again."
        coordinator.poll()
        environment.send(.focusChanged)
        await settle()
        XCTAssertEqual(runtime.requests.count, checks)
        XCTAssertTrue(overlay.shown.isEmpty)

        let other = FakeField("Another field is teh best.")
        environment.fields[43] = other
        environment.frontmostApplication = 43
        environment.send(.applicationActivated)
        await settle()
        XCTAssertEqual(checkedTexts.last, "Another field is teh best.", "Other apps are still checked")

        environment.frontmostApplication = 42
        environment.send(.applicationActivated)
        disabled.enable("com.example.writer")
        await settle()
        XCTAssertEqual(checkedTexts.last, "She go to teh store again.")
        XCTAssertEqual(overlay.sources, ["go", "teh"])
    }

    func testDisabledApplicationsPersistSortedByName() throws {
        let suite = "GrammarCheckerDisabledTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DisabledApplications(defaults: defaults)
        var notifications = 0
        let observer = NotificationCenter.default.addObserver(
            forName: .disabledApplicationsDidChange, object: store, queue: nil
        ) { _ in notifications += 1 }
        defer { NotificationCenter.default.removeObserver(observer) }

        store.disable(TargetApplication(bundleID: "com.hnc.Discord", name: "Discord"))
        store.disable(TargetApplication(bundleID: "com.apple.mail", name: "mail"))
        store.disable(TargetApplication(bundleID: "com.tinyspeck.slackmacgap", name: "Slack"))
        store.enable("com.tinyspeck.slackmacgap")
        store.enable("com.not.there")
        XCTAssertEqual(notifications, 4)
        XCTAssertEqual(DisabledApplications(defaults: defaults).all.map(\.name), ["Discord", "mail"])
        XCTAssertTrue(store.contains("com.hnc.Discord"))
        XCTAssertFalse(store.contains(nil))
    }

    func testImplausibleRangeBoundsAreRejected() {
        let field = CGRect(x: 761, y: 939, width: 554, height: 56)
        XCTAssertTrue(AXTextField.isPlausible(CGRect(x: 828, y: 956, width: 22, height: 22), forFieldAt: field))
        XCTAssertTrue(AXTextField.isPlausible(CGRect(x: 828, y: 956, width: 22, height: 22), forFieldAt: nil))
        XCTAssertFalse(AXTextField.isPlausible(CGRect(x: 0, y: 1117, width: 0, height: 0), forFieldAt: field),
                       "Chromium's empty answer")
        XCTAssertFalse(AXTextField.isPlausible(CGRect(x: 314, y: 33, width: 1414, height: 971), forFieldAt: field),
                       "The whole web view")
        XCTAssertFalse(AXTextField.isPlausible(CGRect(x: 100, y: 100, width: 20, height: 16), forFieldAt: field),
                       "Outside the field")
        XCTAssertFalse(AXTextField.isPlausible(.infinite, forFieldAt: field))
    }

    func testOnlyTextThatAcceptsTypingIsChecked() {
        func editable(_ role: String, subrole: String? = nil, selectedTextIsSettable: Bool) -> Bool {
            AXTextField.isSupportedEditable(role: role, subrole: subrole, selectedTextIsSettable: selectedTextIsSettable)
        }
        XCTAssertTrue(editable("AXTextArea", selectedTextIsSettable: true), "Native or web text view")
        XCTAssertTrue(editable("AXTextField", selectedTextIsSettable: true))
        XCTAssertTrue(editable("AXComboBox", selectedTextIsSettable: true))
        XCTAssertFalse(editable("AXTextArea", selectedTextIsSettable: false), "Terminal view (iTerm2, Terminal, Ghostty)")
        XCTAssertFalse(editable("AXTextField", selectedTextIsSettable: false), "Read-only label")
        XCTAssertFalse(editable("AXTextField", subrole: "AXSecureTextField", selectedTextIsSettable: true), "Password")
        XCTAssertFalse(editable("AXStaticText", selectedTextIsSettable: true))
    }

    func testAcceptIsSkippedWhenTheFieldNoLongerMatches() async {
        await startReady()
        field.text = "Completely different."
        let clears = overlay.clearCount
        overlay.accept("teh")
        XCTAssertEqual(field.text, "Completely different.")
        XCTAssertEqual(overlay.clearCount, clears + 1)
        XCTAssertEqual(coordinator.lastDiagnostic, "accept skipped: field text no longer matches the suggestion")
    }

    func testDismissedSuggestionStaysHiddenAcrossEditsAndRefocus() async {
        await startReady()
        overlay.dismiss("teh")
        XCTAssertEqual(overlay.sources, ["go"])

        field.text = "She go to teh store today."
        environment.send(.focusChanged)
        await settle()
        XCTAssertEqual(checkedTexts.last, "She go to teh store today.")
        XCTAssertEqual(overlay.sources, ["go"])

        let other = FakeField("Another field.")
        environment.fields[43] = other
        environment.frontmostApplication = 43
        environment.send(.applicationActivated)
        await settle()
        XCTAssertTrue(overlay.shown.isEmpty)

        environment.frontmostApplication = 42
        environment.send(.applicationActivated)
        await settle()
        XCTAssertEqual(overlay.sources, ["go"], "Dismissals are restored for the same text")
    }

    func testEditsCarryUntouchedSuggestionsBeforeTheRecheck() async {
        await startReady()
        let gates = RequestGate()
        let respond = runtime.respond
        runtime.respond = { request in
            await gates.park()
            return try await respond(request)
        }
        field.text = "He goes to teh store."
        environment.send(.focusChanged)
        XCTAssertEqual(overlay.sources, ["teh"])
        XCTAssertEqual(overlay.shown.first?.1, field.bounds(for: NSRange(location: 11, length: 3)))
        await waitUntil {
            gates.count == SuggestionPass.correctionModelPasses.count
        }
        runtime.respond = respond
        gates.resumeAll()
        await settle()
        XCTAssertEqual(overlay.sources, ["teh"])
    }

    func testDiscardsResultsForTextThatChangedDuringTheCheck() async {
        await manager.prepare()
        let respond = runtime.respond
        runtime.respond = { [unowned self] request in
            self.field.text = "Changed while checking."
            return try await respond(request)
        }
        coordinator.start()
        await settle()
        XCTAssertTrue(overlay.shown.isEmpty)
    }

    func testMovingFocusToAnotherFieldClearsAndChecksIt() async {
        await startReady()
        let second = FakeField("Teh second field.")
        environment.fields[42] = second
        runtime.respond = { request in
            editsJSON(request.text.contains("Teh")
                ? [(source: "Teh", replacement: "The", category: "spelling", confidence: 0.99, rationale: "Misspelling")]
                : [])
        }
        environment.send(.focusChanged)
        XCTAssertTrue(overlay.shown.isEmpty)
        await settle()
        XCTAssertEqual(overlay.sources, ["Teh"])
        XCTAssertEqual(environment.observedFields.count, 2)
    }

    func testMoveEventsRedrawTheCurrentSuggestions() async {
        await startReady()
        let shows = overlay.showCount
        environment.send(.moved)
        XCTAssertEqual(overlay.showCount, shows + 1)
        XCTAssertEqual(overlay.sources, ["go", "teh"])
    }

    func testStopClearsTheOverlayAndStopsObserving() async {
        await startReady()
        coordinator.stop()
        XCTAssertFalse(coordinator.running)
        XCTAssertTrue(overlay.shown.isEmpty)
        XCTAssertEqual(environment.stopCount, 1)
        coordinator.start()
        coordinator.start()
        XCTAssertTrue(coordinator.running)
    }

    func testFailedCheckIsNotRepeatedUntilTheTextChanges() async {
        await manager.prepare()
        runtime.respond = { _ in throw TestError(message: "boom") }
        coordinator.start()
        await settle()
        XCTAssertEqual(coordinator.recentDiagnostics.last(where: { $0.contains("failed") }), "suggestion check failed: boom")
        let count = runtime.requests.count

        environment.send(.focusChanged)
        await settle()
        XCTAssertEqual(runtime.requests.count, count)

        field.text = "She go to teh shop."
        environment.send(.focusChanged)
        await settle()
        XCTAssertGreaterThan(runtime.requests.count, count)
    }

    func testPollingRereadsTextOnlyWhenNeeded() async throws {
        await startReady()
        coordinator.poll()
        let reads = field.textReads
        coordinator.poll()
        coordinator.poll()
        XCTAssertEqual(field.textReads, reads, "Unchanged length within the interval skips the read")

        field.characterCountOverride = 99
        coordinator.poll()
        XCTAssertGreaterThan(field.textReads, reads, "A length change forces a read")

        let afterLengthChange = field.textReads
        try await Task.sleep(for: .milliseconds(350))
        coordinator.poll()
        XCTAssertGreaterThan(field.textReads, afterLengthChange, "The periodic full read catches same-length edits")

        environment.send(.valueChanged)
        try await Task.sleep(for: .milliseconds(50))
        let afterValueEvent = field.textReads
        try await Task.sleep(for: .milliseconds(350))
        coordinator.poll()
        XCTAssertEqual(field.textReads, afterValueEvent, "Fields that report edits are not polled")
    }

    func testSelectionEventsRefreshOnlyFieldsWithoutValueNotifications() async throws {
        await startReady()
        var reads = field.textReads
        environment.send(.selectionChanged)
        XCTAssertGreaterThan(field.textReads, reads)

        environment.send(.valueChanged)
        environment.send(.valueChanged)
        environment.send(.valueChanged)
        try await Task.sleep(for: .milliseconds(80))
        reads = field.textReads
        environment.send(.selectionChanged)
        XCTAssertEqual(field.textReads, reads)
    }

    func testValueChangeBurstsAreCoalescedIntoOneRefresh() async throws {
        await startReady()
        let reads = field.textReads
        for _ in 0..<10 { environment.send(.valueChanged) }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(field.textReads, reads + 1)
    }

    func testSuggestionsWithoutScreenBoundsAreNotDrawn() async {
        field.hasBounds = { $0.location != 4 }
        await startReady()
        XCTAssertEqual(overlay.sources, ["teh"])
        XCTAssertEqual(coordinator.displayed?.shown.map(\.source), ["go", "teh"])
    }

    func testDisplayedSuggestionsCarryDismissalsToNewText() {
        let old = "She go to teh store."
        let state = DisplayedSuggestions(
            text: old,
            shown: [suggestion("She go", in: old, to: "She goes")],
            dismissed: [suggestion("teh", in: old, to: "the")]
        )
        XCTAssertEqual(state.carried(to: old).shown, state.shown)
        let new = "Now she go to teh store."
        let carried = state.carried(to: new)
        XCTAssertTrue(carried.shown.isEmpty)
        XCTAssertEqual(carried.dismissed, [suggestion("teh", in: new, to: "the")])
    }
}

/// Holds every in-flight pass of one check so a test can look at the overlay
/// before any of them returns.
private final class RequestGate: @unchecked Sendable {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private let lock = NSLock()

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return continuations.count
    }

    func park() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            continuations.append(continuation)
            lock.unlock()
        }
    }

    func resumeAll() {
        lock.lock()
        let pending = continuations
        continuations.removeAll()
        lock.unlock()
        pending.forEach { $0.resume() }
    }
}
