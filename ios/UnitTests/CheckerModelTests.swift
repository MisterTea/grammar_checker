import XCTest
@testable import GrammarChecker

@MainActor
final class CheckerModelTests: XCTestCase {
    private func makeChecker() -> FakeChecker {
        let checker = FakeChecker()
        checker.corrections = { $0.contains("Teh") ? [EditSpec(source: "Teh", replacement: "The")] : [] }
        checker.style = { text in
            text.contains("due to the fact that")
                ? [EditSpec(source: "due to the fact that", replacement: "because", category: "style",
                            confidence: 0.95, rationale: "More concise")]
                : []
        }
        return checker
    }

    func testReportsModelLoading() async {
        let checker = makeChecker()
        let model = CheckerModel(checker: checker)
        XCTAssertEqual(model.statusText, "Model not loaded")
        await model.initializeModel()
        XCTAssertEqual(model.statusText, "Model ready")
        XCTAssertNil(model.errorText)

        checker.initializeError = TestError(message: "no model")
        await model.initializeModel()
        XCTAssertEqual(model.statusText, "Model error")
        XCTAssertEqual(model.errorText, "no model")
    }

    func testShowsCorrectionsThenTheFinalRevision() async {
        let checker = makeChecker()
        checker.holdsStyle = true
        let model = CheckerModel(checker: checker, inputText: "  Teh cat sat due to the fact that it rained.  ")
        XCTAssertTrue(model.canCheck)
        let task = model.check()
        XCTAssertTrue(model.isChecking)
        XCTAssertFalse(model.canCheck)
        XCTAssertNil(model.check(), "Only one check runs at a time")
        await waitUntil { checker.isHoldingStyle }
        XCTAssertEqual(model.outputText, "The cat sat due to the fact that it rained.")
        checker.releaseStyle()
        await task?.value
        XCTAssertEqual(model.outputText, "The cat sat because it rained.")
        XCTAssertFalse(model.isChecking)
        XCTAssertEqual(checker.checked, ["Teh cat sat due to the fact that it rained."])
    }

    func testBlankInputIsNotChecked() {
        let model = CheckerModel(checker: makeChecker(), inputText: " \n")
        XCTAssertFalse(model.canCheck)
        XCTAssertNil(model.check())
    }

    func testShowsCheckErrors() async {
        let checker = makeChecker()
        checker.error = TestError(message: "boom")
        let model = CheckerModel(checker: checker, inputText: "Teh cat.")
        await model.check()?.value
        XCTAssertEqual(model.errorText, "boom")
        XCTAssertFalse(model.isChecking)
    }
}

@MainActor
final class ScriptedGrammarCheckerTests: XCTestCase {
    private var container: URL!

    override func setUpWithError() throws {
        container = try temporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: container)
    }

    private func install(_ script: ScriptedGrammarChecker.Script) throws -> ScriptedGrammarChecker {
        let json = String(decoding: try JSONEncoder().encode(script), as: UTF8.self)
        ScriptedGrammarChecker.install(from: [ScriptedGrammarChecker.environmentKey: json], container: container)
        return try XCTUnwrap(ScriptedGrammarChecker.installed(container: container))
    }

    private func edit(_ source: String, _ replacement: String, _ category: String = "spelling") -> ScriptedGrammarChecker.Edit {
        .init(source: source, replacement: replacement, category: category, confidence: 0.99, rationale: "More concise")
    }

    func testInstallsAndRemovesTheScript() throws {
        XCTAssertNil(ScriptedGrammarChecker.installed(container: container))
        _ = try install(.init())
        ScriptedGrammarChecker.install(from: [:], container: container)
        XCTAssertNil(ScriptedGrammarChecker.installed(container: container))
        XCTAssertNil(ScriptedGrammarChecker.installed(container: nil))
        ScriptedGrammarChecker.install(from: [ScriptedGrammarChecker.environmentKey: "{}"], container: nil)
    }

    func testAnswersEachPassFromItsRules() async throws {
        let checker = try install(.init(rules: [
            .init(pass: "corrections", contains: "teh", edits: [edit("teh", "the")]),
            .init(pass: "style", contains: "due to the fact that", edits: [edit("due to the fact that", "because", "style")])
        ]))
        try await checker.initializeIfNeeded()
        var early: String?
        let result = try await checker.checkGrammar(" teh cat sat due to the fact that it rained. ") {
            early = try? $0.revised()
        }
        XCTAssertEqual(early, "the cat sat due to the fact that it rained.")
        XCTAssertEqual(try result.revised(), "the cat sat because it rained.")
        XCTAssertEqual(checker.checkedTexts, ["teh cat sat due to the fact that it rained."])
        let blank = try await checker.checkGrammar("  ")
        XCTAssertTrue(blank.outputs.isEmpty)
    }

    func testScriptedDelaysAndErrors() async throws {
        let checker = try install(.init(rules: [.init(contains: "fail", error: "scripted failure", delayMs: 20)],
                                        loadDelayMs: 5))
        try await checker.initializeIfNeeded()
        let started = Date()
        do {
            _ = try await checker.checkGrammar("fail")
            XCTFail("Expected the scripted error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "scripted failure")
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.02)

        let failing = try install(.init(loadError: "no model"))
        do {
            try await failing.initializeIfNeeded()
            XCTFail("Expected the load error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "no model")
        }
    }
}
