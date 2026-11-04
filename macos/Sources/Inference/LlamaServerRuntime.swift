import Darwin
import Foundation

final class LlamaServerRuntime: TextGenerating {
    private let port: Int
    private let executableURL: URL?
    private let startupAttempts: Int
    private var process: Process?
    private var loaded = false
    var isReady: Bool { loaded && process?.isRunning == true }
    var residentProcessIdentifier: pid_t? { process?.processIdentifier }

    /// `executableURL` overrides the bundled server; `startupAttempts` health
    /// checks run half a second apart.
    init(port: Int = 39281, executableURL: URL? = nil, startupAttempts: Int = 180) {
        self.port = port
        self.executableURL = executableURL
        self.startupAttempts = startupAttempts
    }

    func load(modelURL: URL) async throws {
        unload()
        let executable = try serverExecutable()
        let process = Process()
        process.executableURL = executable
        process.arguments = [
            "--model", modelURL.path,
            "--host", "127.0.0.1",
            "--port", String(port),
            // Grammar and punctuation run together; style is deferred and
            // reuses a slot. Native spelling needs no model context.
            "--ctx-size", String(4096 * SuggestionPass.correctionModelPasses.count),
            "--n-gpu-layers", "99",
            "--parallel", String(SuggestionPass.correctionModelPasses.count),
            "--jinja",
            "--log-disable"
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process

        for _ in 0..<startupAttempts {
            try Task.checkCancellation()
            if !process.isRunning { throw RuntimeError.serverExited }
            if await healthCheck() {
                loaded = true
                // Warm the concurrent correction slots first, then style.
                await withTaskGroup(of: Void.self) { group in
                    for pass in SuggestionPass.correctionModelPasses {
                        group.addTask {
                            _ = try? await self.generate(
                                system: pass.system,
                                prompt: pass.prompt(for: "Ready.")
                            )
                        }
                    }
                }
                _ = try? await generate(
                    system: SuggestionPass.style.system,
                    prompt: SuggestionPrompt.user(text: "Ready.")
                )
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        unload()
        throw RuntimeError.startupTimedOut
    }

    func generate(system: String, prompt: String) async throws -> String {
        // The grammar pass answers with rewritten text; the others with JSON.
        let rewrites = system == SuggestionPrompt.grammarRewrite
        let choice = try await complete(ChatRequest(
            messages: [
                .init(role: "system", content: system),
                .init(role: "user", content: prompt)
            ],
            maxTokens: rewrites || system == SuggestionPrompt.style ? 256 : 160,
            responseFormat: rewrites ? nil : .init(type: "json_object")
        ))
        guard let content = choice.message.content, !content.isEmpty else {
            throw RuntimeError.emptyResponse
        }
        return content
    }

    func yesProbability(system: String, prompt: String, answer: String, question: String) async throws -> Double {
        let choice = try await complete(ChatRequest(
            messages: [
                .init(role: "system", content: system),
                .init(role: "user", content: prompt),
                .init(role: "assistant", content: answer),
                .init(role: "user", content: question)
            ],
            maxTokens: 1,
            logprobs: true,
            topLogprobs: 10
        ))
        let top = choice.logprobs?.content.first?.topLogprobs ?? []
        func probability(_ word: String) -> Double {
            top.filter { $0.token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == word }
                .reduce(0) { $0 + exp($1.logprob) }
        }
        let yes = probability("yes"), no = probability("no")
        return yes + no > 0 ? yes / (yes + no) : 0
    }

    private func complete(_ body: ChatRequest) async throws -> ChatResponse.Choice {
        guard isReady else { throw RuntimeError.notReady }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 180
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw RuntimeError.badResponse(String(data: data, encoding: .utf8) ?? "unknown response")
        }
        guard let choice = try JSONDecoder().decode(ChatResponse.self, from: data).choices.first else {
            throw RuntimeError.emptyResponse
        }
        return choice
    }

    func unload() {
        loaded = false
        guard let process else { return }
        self.process = nil
        if process.isRunning {
            process.terminate()
            let deadline = Date().addingTimeInterval(3)
            while process.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }

    deinit {
        unload()
    }

    private func healthCheck() async -> Bool {
        do {
            let url = URL(string: "http://127.0.0.1:\(port)/health")!
            let (_, response) = try await URLSession.shared.data(from: url)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    private func serverExecutable() throws -> URL {
        if let executableURL {
            guard FileManager.default.isExecutableFile(atPath: executableURL.path) else { throw RuntimeError.serverMissing }
            return executableURL
        }
        if let override = ProcessInfo.processInfo.environment["LLAMA_SERVER_PATH"] {
            let url = URL(fileURLWithPath: override)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        let candidates = [
            Bundle.main.resourceURL?.appendingPathComponent("Tools/llama-server"),
            Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/llama-server")
        ].compactMap { $0 }
        if let match = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) {
            return match
        }
        throw RuntimeError.serverMissing
    }
}

private struct ChatRequest: Encodable {
    struct Message: Encodable {
        let role: String
        let content: String
    }
    struct ResponseFormat: Encodable {
        let type: String
    }
    let messages: [Message]
    var temperature: Double = 0
    let maxTokens: Int
    var chatTemplateKwargs = ["enable_thinking": false]
    var responseFormat: ResponseFormat?
    var logprobs: Bool?
    var topLogprobs: Int?

    enum CodingKeys: String, CodingKey {
        case messages, temperature, logprobs
        case maxTokens = "max_tokens"
        case chatTemplateKwargs = "chat_template_kwargs"
        case responseFormat = "response_format"
        case topLogprobs = "top_logprobs"
    }
}

private struct ChatResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable { let content: String? }
        struct Logprobs: Decodable {
            struct Token: Decodable {
                struct Alternative: Decodable {
                    let token: String
                    let logprob: Double
                }
                let topLogprobs: [Alternative]

                enum CodingKeys: String, CodingKey {
                    case topLogprobs = "top_logprobs"
                }
            }
            let content: [Token]
        }
        let message: Message
        let logprobs: Logprobs?
    }
    let choices: [Choice]
}

private enum RuntimeError: LocalizedError {
    case serverMissing
    case serverExited
    case startupTimedOut
    case notReady
    case badResponse(String)
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .serverMissing: return "The bundled llama.cpp server is missing. Run macos/scripts/bootstrap_llama.sh."
        case .serverExited: return "llama.cpp exited while loading the model."
        case .startupTimedOut: return "llama.cpp did not become ready in time."
        case .notReady: return "llama.cpp is not ready."
        case .badResponse(let value): return "llama.cpp returned an error: \(value)"
        case .emptyResponse: return "The model returned an empty response."
        }
    }
}
