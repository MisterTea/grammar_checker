import XCTest
@testable import GrammarChecker

/// Loads the real model in-process. Opt-in: set `TEST_RUNNER_GRAMMAR_LIVE=1`
/// and put the model in the simulator's app group (see `run_e2e.sh`).
@MainActor
final class LiveRuntimeTests: XCTestCase {
    func testGemmaFixesSpellingThroughLlamaRuntime() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["GRAMMAR_LIVE"] == "1", "Live model tests are opt-in")
        let model = try XCTUnwrap(GemmaModelStore.appGroupContainer())
            .appendingPathComponent("Models/\(GemmaModelStore.modelFileName)")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: model.path), "The model is not in the app group")

        let runtime = try await LlamaRuntime.load(path: model.path)
        let checker = GemmaGrammarChecker { runtime }
        let result = try await checker.checkGrammar("Teh report is ready.")
        XCTAssertEqual(try result.revised(), "The report is ready.")
        let clean = try await checker.checkGrammar("The report is clear and complete.")
        XCTAssertTrue(try clean.edits().isEmpty)
    }
}
