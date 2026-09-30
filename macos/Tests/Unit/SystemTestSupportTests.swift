import XCTest
@testable import GrammarChecker

final class ScriptedRuntimeTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func write(_ script: ScriptedRuntime.Script) throws -> URL {
        let url = directory.appendingPathComponent("script.json")
        try JSONEncoder().encode(script).write(to: url)
        return url
    }

    private func edit(_ source: String, _ replacement: String, _ category: String) -> ScriptedRuntime.Edit {
        .init(source: source, replacement: replacement, category: category, confidence: 0.99, rationale: "Because")
    }

    func testAnswersFromTheFirstMatchingRuleForEachPass() async throws {
        let url = try write(.init(rules: [
            .init(pass: "corrections", contains: "teh", edits: [edit("teh", "the", "spelling")]),
            .init(pass: "style", contains: "teh", edits: [edit("store", "shop", "style")]),
            .init(pass: nil, contains: "teh", edits: [edit("never", "used", "grammar")])
        ]))
        let log = directory.appendingPathComponent("requests.log")
        let runtime = ScriptedRuntime(scriptURL: url, requestLogURL: log)
        try await runtime.load(modelURL: url)
        XCTAssertTrue(runtime.isReady)

        let prompt = SuggestionPrompt.user(text: "teh store")
        let corrections = try SuggestionParser.parse(
            try await runtime.generate(system: SuggestionPass.corrections.system, prompt: prompt)
        )
        let style = try SuggestionParser.parse(try await runtime.generate(system: SuggestionPass.style.system, prompt: prompt))
        let unmatched = try await runtime.generate(system: SuggestionPass.style.system, prompt: "nothing")
        XCTAssertEqual(corrections.map(\.replacement), ["the"])
        XCTAssertEqual(style.map(\.replacement), ["shop"])
        XCTAssertEqual(unmatched, #"{"edits":[]}"#)

        let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].hasPrefix("corrections\t"))
        XCTAssertTrue(lines[0].hasSuffix("teh store"))
        XCTAssertTrue(lines[1].hasPrefix("style\t"))

        runtime.unload()
        XCTAssertFalse(runtime.isReady)
    }

    func testRereadsTheScriptOnEveryRequest() async throws {
        let url = try write(.init())
        let runtime = ScriptedRuntime(scriptURL: url)
        try await runtime.load(modelURL: url)
        let before = try await runtime.generate(system: "", prompt: "teh")
        _ = try write(.init(rules: [.init(contains: "teh", edits: [edit("teh", "the", "spelling")])]))
        let after = try await runtime.generate(system: "", prompt: "teh")
        XCTAssertEqual(before, #"{"edits":[]}"#)
        XCTAssertEqual(try SuggestionParser.parse(after).count, 1)
    }

    func testScriptedErrorsAndDelays() async throws {
        let url = try write(.init(
            rules: [.init(contains: "fail", error: "scripted failure", delayMs: 50)],
            loadDelayMs: 10
        ))
        let runtime = ScriptedRuntime(scriptURL: url)
        do {
            _ = try await runtime.generate(system: "", prompt: "fail")
            XCTFail("Expected not-ready error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "scripted runtime is not loaded")
        }
        try await runtime.load(modelURL: url)
        let started = Date()
        do {
            _ = try await runtime.generate(system: "", prompt: "fail")
            XCTFail("Expected scripted error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "scripted failure")
        }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.05)
    }

    func testScriptedLoadFailure() async throws {
        let url = try write(.init(loadError: "no model"))
        let runtime = ScriptedRuntime(scriptURL: url)
        do {
            try await runtime.load(modelURL: url)
            XCTFail("Expected load error")
        } catch {
            XCTAssertEqual(error.localizedDescription, "no model")
        }
        XCTAssertFalse(runtime.isReady)
    }
}

@MainActor
final class SystemTestConfigurationTests: XCTestCase {
    func testRequiresAScript() {
        XCTAssertNil(SystemTestConfiguration(environment: [:]))
        let live = SystemTestConfiguration(environment: ["GRAMMAR_CHECKER_STATE_FILE": "/tmp/state.json"])
        XCTAssertNil(live?.scriptURL, "A state file alone keeps the real model")
        let configuration = SystemTestConfiguration(environment: [
            "GRAMMAR_CHECKER_SCRIPT": "/tmp/script.json",
            "GRAMMAR_CHECKER_SCRIPT_LOG": "/tmp/log",
            "GRAMMAR_CHECKER_STATE_FILE": "/tmp/state.json"
        ])
        XCTAssertEqual(configuration?.scriptURL?.path, "/tmp/script.json")
        XCTAssertEqual(configuration?.requestLogURL?.path, "/tmp/log")
        XCTAssertEqual(configuration?.stateURL?.path, "/tmp/state.json")
    }

    func testRecorderMirrorsOverlayAndAppState() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stateURL = directory.appendingPathComponent("state.json")
        let script = directory.appendingPathComponent("script.json")
        try JSONEncoder().encode(ScriptedRuntime.Script()).write(to: script)

        let configuration = try XCTUnwrap(SystemTestConfiguration(environment: [
            "GRAMMAR_CHECKER_SCRIPT": script.path,
            "GRAMMAR_CHECKER_STATE_FILE": stateURL.path
        ]))
        let controller = try configuration.makeController()
        XCTAssertTrue(controller.enabled)
        func state() throws -> SystemTestStateRecorder.State {
            try JSONDecoder().decode(SystemTestStateRecorder.State.self, from: Data(contentsOf: stateURL))
        }
        XCTAssertEqual(try state().modelState, "Model not downloaded")

        let inner = FakeOverlay()
        let recorder = SystemTestStateRecorder(url: stateURL)
        let overlay = RecordingOverlay(wrapping: inner, recorder: recorder)
        let text = "She go home."
        let shown = suggestion("She go", in: text, to: "She goes", category: .grammar)
        overlay.show(suggestions: [(shown, CGRect(x: 1, y: 2, width: 3, height: 4))], onAccept: { _ in }, onDismiss: { _ in })
        XCTAssertEqual(inner.sources, ["She go"])
        XCTAssertEqual(try state().underlines, [
            .init(source: "She go", replacement: "She goes", category: "grammar", x: 1, y: 2, width: 3, height: 4)
        ])
        let sequence = try state().sequence
        overlay.clear()
        XCTAssertTrue(inner.shown.isEmpty)
        XCTAssertTrue(try state().underlines.isEmpty)
        XCTAssertGreaterThan(try state().sequence, sequence)
    }
}
