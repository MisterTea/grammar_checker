import Darwin
import XCTest
@testable import GrammarChecker

final class LlamaServerRuntimeTests: XCTestCase {
    private static let fakeServer = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("fake-llama-server.py")
    private var directory: URL!
    private var runtimes: [LlamaServerRuntime] = []

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        chmod(Self.fakeServer.path, 0o755)
    }

    override func tearDownWithError() throws {
        runtimes.forEach { $0.unload() }
        try? FileManager.default.removeItem(at: directory)
    }

    private func model(_ mode: String) throws -> URL {
        let url = directory.appendingPathComponent("\(mode).gguf")
        try Data("\(mode)\n".utf8).write(to: url)
        return url
    }

    private func runtime(attempts: Int = 40, executable: URL = fakeServer) -> LlamaServerRuntime {
        let runtime = LlamaServerRuntime(
            port: Int.random(in: 41_000..<49_000),
            executableURL: executable,
            startupAttempts: attempts
        )
        runtimes.append(runtime)
        return runtime
    }

    private func loggedPrompts(_ model: URL) -> [String] {
        let log = (try? String(contentsOf: URL(fileURLWithPath: model.path + ".log"), encoding: .utf8)) ?? ""
        return log.split(separator: "\n").map(String.init)
    }

    private func lastFollowUp(_ model: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: model.path + ".followup.json")) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func assertThrows(
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("Expected \(message)", file: file, line: line)
        } catch {
            XCTAssertEqual(error.localizedDescription, message, file: file, line: line)
        }
    }

    func testLoadWarmsEachPassAndSendsDeterministicJSONRequests() async throws {
        let model = try model("ok")
        let runtime = runtime()
        try await runtime.load(modelURL: model)
        XCTAssertTrue(runtime.isReady)
        XCTAssertEqual(
            loggedPrompts(model).count,
            SuggestionPass.correctionModelPasses.count + 1
        )
        XCTAssertTrue(loggedPrompts(model).allSatisfy { $0.hasSuffix("Ready.") })

        let echoed = try await runtime.generate(system: "SYSTEM", prompt: "USER")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(echoed.utf8)) as? [String: Any])
        XCTAssertEqual(body["temperature"] as? Double, 0)
        XCTAssertEqual(body["max_tokens"] as? Int, 160)
        XCTAssertEqual((body["response_format"] as? [String: String])?["type"], "json_object")
        XCTAssertEqual((body["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertEqual(messages, [["role": "system", "content": "SYSTEM"], ["role": "user", "content": "USER"]])
    }

    func testGrammarRewriteRequestsPlainTextWithoutReasoning() async throws {
        let runtime = runtime()
        try await runtime.load(modelURL: try model("ok"))
        let echoed = try await runtime.generate(system: SuggestionPrompt.grammarRewrite, prompt: "USER")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(echoed.utf8)) as? [String: Any])
        XCTAssertEqual(body["max_tokens"] as? Int, 256)
        XCTAssertEqual((body["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)
        XCTAssertNil(body["response_format"])
    }

    func testYesProbabilityAsksTheFollowUpInTheSameConversation() async throws {
        let model = try model("ok")
        let runtime = runtime()
        try await runtime.load(modelURL: model)
        let probability = try await runtime.yesProbability(
            system: "SYSTEM", prompt: "USER", answer: "REWRITE", question: "BETTER?"
        )
        XCTAssertEqual(probability, 0.8, accuracy: 1e-6)
        let body = try XCTUnwrap(lastFollowUp(model))
        XCTAssertEqual(body["max_tokens"] as? Int, 1)
        XCTAssertEqual(body["top_logprobs"] as? Int, 10)
        XCTAssertEqual((body["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)
        XCTAssertEqual(body["messages"] as? [[String: String]], [
            ["role": "system", "content": "SYSTEM"],
            ["role": "user", "content": "USER"],
            ["role": "assistant", "content": "REWRITE"],
            ["role": "user", "content": "BETTER?"]
        ])
    }

    func testUnloadTerminatesTheServer() async throws {
        let runtime = runtime()
        try await runtime.load(modelURL: try model("ok"))
        let pid = try XCTUnwrap(runtime.residentProcessIdentifier)
        XCTAssertEqual(kill(pid, 0), 0)
        runtime.unload()
        XCTAssertFalse(runtime.isReady)
        XCTAssertNil(runtime.residentProcessIdentifier)
        XCTAssertNotEqual(kill(pid, 0), 0)
        await assertThrows("llama.cpp is not ready.") { _ = try await runtime.generate(system: "s", prompt: "p") }
    }

    func testAServerThatExitsAfterLoadingIsNotReady() async throws {
        let runtime = runtime()
        try await runtime.load(modelURL: try model("ok"))
        let pid = try XCTUnwrap(runtime.residentProcessIdentifier)
        kill(pid, SIGKILL)
        for _ in 0..<50 where runtime.isReady { usleep(20_000) }
        XCTAssertFalse(runtime.isReady)
        try await runtime.load(modelURL: try model("ok"))
        XCTAssertTrue(runtime.isReady)
    }

    func testUnloadKillsAServerThatIgnoresTermination() async throws {
        let runtime = runtime()
        try await runtime.load(modelURL: try model("stubborn"))
        let pid = try XCTUnwrap(runtime.residentProcessIdentifier)
        runtime.unload()
        usleep(100_000)
        XCTAssertNotEqual(kill(pid, 0), 0)
    }

    func testReloadReplacesTheRunningServer() async throws {
        let runtime = runtime()
        try await runtime.load(modelURL: try model("ok"))
        let first = try XCTUnwrap(runtime.residentProcessIdentifier)
        try await runtime.load(modelURL: try model("ok"))
        XCTAssertNotEqual(runtime.residentProcessIdentifier, first)
        XCTAssertNotEqual(kill(first, 0), 0)
    }

    func testReportsServerErrors() async throws {
        let runtime = runtime()
        try await runtime.load(modelURL: try model("error"))
        await assertThrows(#"llama.cpp returned an error: {"error":"boom"}"#) {
            _ = try await runtime.generate(system: "s", prompt: "p")
        }
    }

    func testRejectsEmptyResponses() async throws {
        let runtime = runtime()
        try await runtime.load(modelURL: try model("empty"))
        await assertThrows("The model returned an empty response.") {
            _ = try await runtime.generate(system: "s", prompt: "p")
        }
    }

    func testReportsAServerThatExitsDuringStartup() async throws {
        let runtime = runtime()
        let model = try model("exit")
        await assertThrows("llama.cpp exited while loading the model.") { try await runtime.load(modelURL: model) }
        XCTAssertFalse(runtime.isReady)
    }

    func testGivesUpOnAServerThatNeverBecomesHealthy() async throws {
        let runtime = runtime(attempts: 2)
        let model = try model("unhealthy")
        await assertThrows("llama.cpp did not become ready in time.") { try await runtime.load(modelURL: model) }
        XCTAssertNil(runtime.residentProcessIdentifier)
    }

    func testReportsAMissingServer() async throws {
        let runtime = runtime(executable: directory.appendingPathComponent("missing"))
        let model = try model("ok")
        await assertThrows(
            "The bundled llama.cpp server is missing. Run macos/scripts/bootstrap_llama.sh."
        ) { try await runtime.load(modelURL: model) }
    }
}
