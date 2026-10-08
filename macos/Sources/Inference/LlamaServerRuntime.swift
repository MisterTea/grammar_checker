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
            // One 4096-token slot per suggestion pass, so each keeps its own
            // system prompt cached.
            "--ctx-size", String(4096 * SuggestionPass.allCases.count),
            "--n-gpu-layers", "99",
            "--parallel", String(SuggestionPass.allCases.count),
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
                // Populates each slot's prompt cache with its system prompt so
                // the first real check only processes the user text.
                await withTaskGroup(of: Void.self) { group in
                    for pass in SuggestionPass.allCases {
                        group.addTask {
                            _ = try? await self.generate(
                                system: pass.system,
                                prompt: SuggestionPrompt.user(text: "Ready.")
                            )
                        }
                    }
                }
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        unload()
        throw RuntimeError.startupTimedOut
    }

    func generate(system: String, prompt: String) async throws -> String {
        guard isReady else { throw RuntimeError.notReady }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 180
        request.httpBody = try JSONEncoder().encode(ChatRequest(
            messages: [
                .init(role: "system", content: system),
                .init(role: "user", content: prompt)
            ],
            temperature: 0,
            maxTokens: 384,
            chatTemplateKwargs: ["enable_thinking": false],
            responseFormat: .init(type: "json_object")
        ))
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw RuntimeError.badResponse(String(data: data, encoding: .utf8) ?? "unknown response")
        }
        let decoded = try JSONDecoder().decode(ChatResponse.self, from: data)
        guard let content = decoded.choices.first?.message.content, !content.isEmpty else {
            throw RuntimeError.emptyResponse
        }
        return content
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
    let temperature: Double
    let maxTokens: Int
    let chatTemplateKwargs: [String: Bool]
    let responseFormat: ResponseFormat

    enum CodingKeys: String, CodingKey {
        case messages, temperature
        case maxTokens = "max_tokens"
        case chatTemplateKwargs = "chat_template_kwargs"
        case responseFormat = "response_format"
    }
}

private struct ChatResponse: Decodable {
    struct Choice: Decodable {
        struct Message: Decodable { let content: String }
        let message: Message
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
