import XCTest
@testable import GrammarChecker

@MainActor
final class KeyboardPanelViewTests: XCTestCase {
    func testStartsIdleWithoutActions() {
        let panel = KeyboardPanelView()
        XCTAssertEqual(panel.statusLabel.text, "Idle")
        XCTAssertEqual(panel.suggestionLabel.text, "")
        XCTAssertTrue(panel.applyButton.isHidden)
        XCTAssertTrue(panel.dismissButton.isHidden)
        XCTAssertFalse(panel.checkButton.isHidden)
    }

    func testRendersTheDisplay() {
        let panel = KeyboardPanelView()
        panel.render(KeyboardSession.Display(status: "Suggestion ready", suggestion: "She goes.", showsActions: true))
        XCTAssertEqual(panel.statusLabel.text, "Suggestion ready")
        XCTAssertEqual(panel.suggestionLabel.text, "She goes.")
        XCTAssertFalse(panel.applyButton.isHidden)
        XCTAssertFalse(panel.dismissButton.isHidden)
    }

    func testButtonsReportTaps() {
        let panel = KeyboardPanelView()
        var taps: [String] = []
        panel.onCheck = { taps.append("check") }
        panel.onApply = { taps.append("apply") }
        panel.onDismiss = { taps.append("dismiss") }
        panel.checkButton.sendActions(for: .touchUpInside)
        panel.applyButton.sendActions(for: .touchUpInside)
        panel.dismissButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(taps, ["check", "apply", "dismiss"])
    }

    func testControlsHaveUITestIdentifiers() {
        let panel = KeyboardPanelView()
        XCTAssertEqual(panel.statusLabel.accessibilityIdentifier, "keyboardStatus")
        XCTAssertEqual(panel.suggestionLabel.accessibilityIdentifier, "keyboardSuggestion")
        XCTAssertEqual(panel.checkButton.accessibilityIdentifier, "keyboardCheck")
        XCTAssertEqual(panel.applyButton.accessibilityIdentifier, "keyboardApply")
        XCTAssertEqual(panel.dismissButton.accessibilityIdentifier, "keyboardDismiss")
        XCTAssertEqual(panel.nextKeyboardButton.accessibilityLabel, "Next keyboard")
    }

    /// The panel wired to a session, as the keyboard does it.
    func testCheckAndApplyThroughTheSession() async {
        let checker = FakeChecker()
        checker.corrections = { $0.contains("teh") ? [EditSpec(source: "teh", replacement: "the")] : [] }
        let document = FakeDocument("I saw teh cat.")
        var timing = KeyboardSession.Timing()
        timing.debounce = .milliseconds(10)
        timing.clearRoundDelay = .zero
        let session = KeyboardSession(checker: checker, document: document, timing: timing)
        let panel = KeyboardPanelView()
        panel.onCheck = { session.checkTapped() }
        panel.onApply = { session.applyTapped() }
        session.onChange = { panel.render($0) }

        panel.checkButton.sendActions(for: .touchUpInside)
        await waitUntil { !panel.applyButton.isHidden }
        XCTAssertEqual(panel.suggestionLabel.text, "I saw the cat.")

        panel.applyButton.sendActions(for: .touchUpInside)
        await waitUntil { document.text == "I saw the cat." }
    }
}
