import XCTest
@testable import GrammarChecker

@MainActor
final class KeyboardSessionTests: XCTestCase {
    private var checker: FakeChecker!
    private var document: FakeDocument!
    private var session: KeyboardSession!
    private var displays: [KeyboardSession.Display] = []

    private let sample = "She go to teh store due to the fact that it rained."

    override func setUp() async throws {
        checker = FakeChecker()
        checker.corrections = { text in
            var edits: [EditSpec] = []
            if text.contains("She go ") { edits.append(EditSpec(source: "She go", replacement: "She goes", category: "grammar")) }
            if text.contains("teh") { edits.append(EditSpec(source: "teh", replacement: "the")) }
            return edits
        }
        checker.style = { text in
            text.contains("due to the fact that")
                ? [EditSpec(source: "due to the fact that", replacement: "because", category: "style",
                            confidence: 0.95, rationale: "More concise")]
                : []
        }
        document = FakeDocument(sample)
        var timing = KeyboardSession.Timing()
        timing.debounce = .milliseconds(10)
        timing.clearRoundDelay = .zero
        session = KeyboardSession(checker: checker, document: document, timing: timing)
        session.onChange = { [unowned self] in self.displays.append($0) }
    }

    private func settle() async {
        await waitUntil { self.session.checkTask != nil }
        while true {
            await session.applyTask?.value
            await session.pendingCheck?.value
            await session.checkTask?.value
            if !session.isChecking && !session.isApplying { break }
        }
    }

    private var statuses: [String] { displays.map(\.status) }

    func testStartReportsTheModelState() async {
        session.start()
        XCTAssertEqual(statuses, ["Preparing Gemma 4 E2B...", "Idle"])
        await waitUntil { self.session.display.status == "Model ready" }

        checker.initializeError = TestError(message: "no model")
        session.start()
        await waitUntil { self.session.display.status == "Model error: no model" }
    }

    func testAnEditChecksAfterADelayAndOffersTheRevision() async {
        session.textDidChange()
        XCTAssertEqual(session.display.status, "Waiting...")
        XCTAssertTrue(checker.checked.isEmpty)
        await settle()
        XCTAssertEqual(checker.checked, [sample])
        XCTAssertEqual(session.display, .init(
            status: "Suggestion",
            suggestion: "She goes to the store because it rained.",
            showsActions: true
        ))
        XCTAssertEqual(statuses, ["Waiting...", "Checking...", "Checking style...", "Suggestion"])
    }

    func testCorrectionsAreOfferedWhileStyleRuns() async {
        checker.holdsStyle = true
        session.checkTapped()
        await waitUntil { self.checker.isHoldingStyle }
        XCTAssertEqual(session.display.status, "Checking style...")
        XCTAssertEqual(session.display.suggestion, "She goes to the store due to the fact that it rained.")
        checker.releaseStyle()
        await settle()
        XCTAssertEqual(session.display.suggestion, "She goes to the store because it rained.")
    }

    func testCleanTextReportsNoChanges() async {
        document.replaceAll("All good here.")
        session.checkTapped()
        await settle()
        XCTAssertEqual(session.display, .init(status: "No changes"))
    }

    func testApplyRewritesTheFieldThroughALaggingProxyAndRechecks() async {
        session.checkTapped()
        await settle()
        document.window = 8
        document.cursor = 10
        session.applyTapped()
        XCTAssertTrue(session.isApplying)
        XCTAssertEqual(session.display.status, "Idle")
        XCTAssertFalse(session.display.showsActions, "Applied edits are no longer offered")
        session.textDidChange()
        await session.applyTask?.value
        XCTAssertGreaterThan(document.deleteCount, 16, "Clearing takes several rounds")
        document.window = nil
        await settle()
        XCTAssertEqual(document.text, "She goes to the store because it rained.")
        XCTAssertEqual(checker.checked.last, "She goes to the store because it rained.")
        XCTAssertEqual(session.display.status, "No changes")
    }

    func testApplyWaitsForTheProxyToShowTheInsertedText() async {
        session.checkTapped()
        await settle()
        document.emptyReadsAfterInsert = 5
        session.applyTapped()
        await session.applyTask?.value
        await settle()
        XCTAssertEqual(document.text, "She goes to the store because it rained.")
        XCTAssertEqual(checker.checked.last, "She goes to the store because it rained.")
        XCTAssertEqual(session.display.status, "No changes", "An empty-looking field right after the insert isn't a cleared field")
    }

    func testAStaleEmptyReadAfterApplyDoesNotResetTheKeyboard() async {
        session.checkTapped()
        await settle()
        session.applyTapped()
        await session.applyTask?.value
        document.readEmptyOnce()
        session.textDidChange()
        XCTAssertEqual(session.display.status, "Waiting...")
        await settle()
        XCTAssertEqual(checker.checked.last, "She goes to the store because it rained.")
        XCTAssertEqual(session.display.status, "No changes")
    }

    func testApplyAndRecheckWorkWhileTheProxyStaysEmptyAfterApply() async {
        document.replaceAll("I recieve teh mail.")
        checker.corrections = { text in
            text.contains("teh") ? [EditSpec(source: "teh", replacement: "the")]
                : text.contains("recieve") ? [EditSpec(source: "recieve", replacement: "receive")] : []
        }
        session.checkTapped()
        await settle()
        document.emptyReadsAfterInsert = 10_000
        session.applyTapped()
        await settle()
        XCTAssertEqual(document.text, "I recieve the mail.")
        XCTAssertEqual(session.display.suggestion, "I receive the mail.")
        session.applyTapped()
        await settle()
        XCTAssertEqual(document.text, "I receive the mail.")
        XCTAssertEqual(session.display.status, "No changes")
    }

    func testRecheckAfterApplyOffersAFixThePreviousCheckMissed() async {
        document.replaceAll("I recieve teh mail.")
        checker.corrections = { text in
            text.contains("teh") ? [EditSpec(source: "teh", replacement: "the")]
                : text.contains("recieve") ? [EditSpec(source: "recieve", replacement: "receive")] : []
        }
        session.checkTapped()
        await settle()
        XCTAssertEqual(session.display.suggestion, "I recieve the mail.")
        session.applyTapped()
        await settle()
        XCTAssertEqual(document.text, "I recieve the mail.")
        XCTAssertEqual(session.display.suggestion, "I receive the mail.")
        session.applyTapped()
        await settle()
        XCTAssertEqual(document.text, "I receive the mail.")
        XCTAssertEqual(session.display.status, "No changes")
    }

    func testDismissedEditsStayHiddenOnLaterChecks() async {
        session.checkTapped()
        await settle()
        session.dismissTapped()
        XCTAssertEqual(session.display, .init(status: "Idle"))
        session.checkTapped()
        await settle()
        XCTAssertEqual(checker.checked.count, 2)
        XCTAssertEqual(session.display.status, "No changes")

        document.insertText(" Later.")
        session.textDidChange()
        await settle()
        XCTAssertEqual(session.display.status, "No changes", "Carried dismissals still hide the edits")
    }

    func testEditsElsewhereKeepTheOfferBeforeTheRecheck() async {
        session.checkTapped()
        await settle()
        document.insertText(" Yes.")
        session.textDidChange()
        XCTAssertEqual(session.display.status, "Waiting...")
        XCTAssertEqual(session.display.suggestion, "She goes to the store because it rained. Yes.")

        document.replaceAll(document.text.replacingOccurrences(of: "teh", with: "tehh"))
        session.textDidChange()
        XCTAssertEqual(session.display.suggestion, "She goes to tehh store because it rained. Yes.",
                       "An edit that touches an offered fix drops it")
    }

    func testChangesDuringACheckTriggerARecheck() async {
        checker.holdsStyle = true
        session.checkTapped()
        await waitUntil { self.checker.isHoldingStyle }
        document.insertText(" More.")
        session.textDidChange()
        await waitUntil { self.session.pendingCheck != nil }
        await session.pendingCheck?.value
        checker.holdsStyle = false
        checker.releaseStyle()
        await settle()
        XCTAssertEqual(checker.checked, [sample, sample + " More."])
    }

    func testCheckTappedDuringACheckQueuesOneRecheck() async {
        checker.holdsStyle = true
        session.checkTapped()
        await waitUntil { self.checker.isHoldingStyle }
        session.checkTapped()
        session.checkTapped()
        checker.holdsStyle = false
        checker.releaseStyle()
        await settle()
        XCTAssertEqual(checker.checked.count, 2)
    }

    func testUnchangedTextIsNotRecheckedAutomatically() async {
        session.textDidChange()
        await settle()
        session.textDidChange()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(checker.checked.count, 1)
    }

    func testCheckErrorsAreShown() async {
        checker.error = TestError(message: "boom")
        session.checkTapped()
        await settle()
        XCTAssertEqual(session.display.status, "Error: boom")
    }

    func testAnEmptyFieldCollapsesTheKeyboardAfterTheDebounce() async {
        session.checkTapped()
        await settle()
        document.replaceAll("   ")
        session.textDidChange()
        XCTAssertEqual(session.display.status, "Waiting...")
        await session.pendingCheck?.value
        XCTAssertEqual(session.display, .init(status: "Idle"))
        XCTAssertNil(session.offered)
        session.checkTapped()
        XCTAssertEqual(checker.checked.count, 1)
    }

    func testApplyAndDismissWithoutAnOfferDoNothing() {
        session.applyTapped()
        session.dismissTapped()
        XCTAssertFalse(session.isApplying)
        XCTAssertTrue(displays.isEmpty)
    }

    func testOfferedEditsCarryAcrossChanges() {
        let edit = TextEdit(start: 10, source: "teh", replacement: "the")
        let offered = OfferedEdits(text: sample, edits: [edit], dismissed: [edit])
        XCTAssertEqual(offered.carried(to: sample), offered)
        let carried = offered.carried(to: "Now " + sample)
        XCTAssertEqual(carried.edits, [TextEdit(start: 14, source: "teh", replacement: "the")])
        XCTAssertEqual(carried.dismissed, carried.edits)
    }
}
