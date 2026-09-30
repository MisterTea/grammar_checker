import Foundation
import llama

protocol TextGenerating: AnyObject {
    func generate(system: String, user: String) async throws -> String
}

@MainActor
final class GemmaGrammarChecker: GrammarChecking {
    /// iOS can create several keyboard view controllers in one extension
    /// process; they must share one multi-gigabyte model.
    static let shared = GemmaGrammarChecker {
        let modelURL = try await GemmaModelStore().prepare()
        return try await LlamaRuntime.load(path: modelURL.path)
    }

    private let loadRuntime: @MainActor () async throws -> TextGenerating
    private var runtimeTask: Task<TextGenerating, Error>?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(loadRuntime: @escaping @MainActor () async throws -> TextGenerating) {
        self.loadRuntime = loadRuntime
    }

    func initializeIfNeeded() async throws {
        _ = try await loadedRuntime()
    }

    private func loadedRuntime() async throws -> TextGenerating {
        if let runtimeTask {
            return try await runtimeTask.value
        }
        let load = loadRuntime
        let task = Task { @MainActor in try await load() }
        runtimeTask = task
        do {
            return try await task.value
        } catch {
            runtimeTask = nil
            throw error
        }
    }

    /// Runs one check at a time; the model has a single context.
    private func acquire() async {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    func checkGrammar(
        _ input: String,
        onCorrections: (SuggestionResult) -> Void
    ) async throws -> SuggestionResult {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            return SuggestionResult(text: input, outputs: [])
        }
        let runtime = try await loadedRuntime()
        await acquire()
        defer { release() }

        var outputs: [(SuggestionPass, String)] = []
        for pass in SuggestionPass.allCases {
            let response = try await runtime.generate(system: pass.system, user: pass.userPrompt(for: text))
            outputs.append((pass, response))
            #if DEBUG
            NSLog("Gemma %@ input: %@ response: %@", "\(pass)", text, response)
            #endif
            if pass == .corrections {
                onCorrections(SuggestionResult(text: text, outputs: outputs))
            }
        }
        return SuggestionResult(text: text, outputs: outputs)
    }
}

/// The macOS llama-server setup in-process: the same GGUF, chat template,
/// greedy decoding, 384-token limit, and `json_object` response grammar.
final class LlamaRuntime: TextGenerating, @unchecked Sendable {
    enum RuntimeError: LocalizedError {
        case loadFailed
        case promptTooLong(Int)
        case decodeFailed(Int32)
        case emptyResponse

        var errorDescription: String? {
            switch self {
            case .loadFailed: return "The Gemma model could not be loaded."
            case .promptTooLong(let count): return "The text is too long to check (\(count) tokens)."
            case .decodeFailed(let code): return "The Gemma model failed while generating (\(code))."
            case .emptyResponse: return "The Gemma model returned an empty response."
            }
        }
    }

    private static let contextTokens: UInt32 = 4_096
    private static let batchTokens: UInt32 = 512
    private static let maxResponseTokens = 384
    /// The grammar llama-server builds for Gemma 4 with
    /// `response_format: json_object`: a fenced JSON object, optionally after
    /// a thought channel. Different rules change greedy output.
    private static let jsonGrammar = #"""
    array ::= "[" space ( value ("," space value)* )? space "]"
    boolean ::= ("true" | "false")
    char ::= [^"\\\x7F\x00-\x1F] | [\\] (["\\bfnrt] | "u" [0-9a-fA-F]{4})
    decimal-part ::= [0-9]{1,16}
    integral-part ::= [0] | [1-9] [0-9]{0,15}
    null ::= "null"
    number ::= ("-"? integral-part) ("." decimal-part)? ([eE] [-+]? integral-part)?
    object ::= "{" space ( string ":" space value ("," space string ":" space value)* )? space "}"
    response-format-schema ::= object
    root ::= start (thought | )? "```json" space response-format-schema space "```"
    space ::= | " " | "\n"{1,2} [ \t]{0,20}
    start ::= "<|turn>model\n"?
    string ::= "\"" char* "\""
    thought ::= "<|channel>thought" space until-7 "<channel|>"
    until-7 ::= | [<] until-7-01 | [^<] until-7
    until-7-01 ::= | [<] until-7-01 | [c] until-7-02 | [^<c] until-7
    until-7-02 ::= | [<] until-7-01 | [h] until-7-03 | [^<h] until-7
    until-7-03 ::= | [<] until-7-01 | [a] until-7-04 | [^<a] until-7
    until-7-04 ::= | [<] until-7-01 | [n] until-7-05 | [^<n] until-7
    until-7-05 ::= | [<] until-7-01 | [n] until-7-06 | [^<n] until-7
    until-7-06 ::= | [<] until-7-01 | [e] until-7-07 | [^<e] until-7
    until-7-07 ::= | [<] until-7-01 | [l] until-7-08 | [^<l] until-7
    until-7-08 ::= | [<] until-7-01 | [|] until-7-09 | [^<|] until-7
    until-7-09 ::= | [<] until-7-01 | [^<>] until-7
    value ::= object | array | string | number | boolean | null
    """#

    private let model: OpaquePointer
    private let context: OpaquePointer
    private let vocab: OpaquePointer
    private let queue = DispatchQueue(label: "com.mistertea.grammarchecker.llama", qos: .userInitiated)

    static func load(path: String) async throws -> LlamaRuntime {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try LlamaRuntime(path: path) })
            }
        }
    }

    private init(path: String) throws {
        llama_backend_init()
        var modelParams = llama_model_default_params()
        #if targetEnvironment(simulator)
        // The simulator's Metal device stalls llama.cpp's kernels.
        modelParams.n_gpu_layers = 0
        #else
        modelParams.n_gpu_layers = 99
        #endif
        guard let model = llama_model_load_from_file(path, modelParams) else {
            throw RuntimeError.loadFailed
        }
        var contextParams = llama_context_default_params()
        contextParams.n_ctx = Self.contextTokens
        contextParams.n_batch = Self.batchTokens
        contextParams.n_ubatch = Self.batchTokens
        let threads = Int32(max(1, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))
        contextParams.n_threads = threads
        contextParams.n_threads_batch = threads
        guard let context = llama_init_from_model(model, contextParams),
              let vocab = llama_model_get_vocab(model) else {
            llama_model_free(model)
            throw RuntimeError.loadFailed
        }
        self.model = model
        self.context = context
        self.vocab = vocab
    }

    deinit {
        llama_free(context)
        llama_model_free(model)
    }

    func generate(system: String, user: String) async throws -> String {
        let prompt = Self.chatPrompt(system: system, user: user)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.complete(prompt) })
            }
        }
    }

    /// Gemma 4's chat template as llama-server renders it with thinking off.
    static func chatPrompt(system: String, user: String) -> String {
        "<|turn>system\n\(system)<turn|>\n<|turn>user\n\(user)<turn|>\n<|turn>model\n"
    }

    private func complete(_ prompt: String) throws -> String {
        llama_memory_clear(llama_get_memory(context), true)
        var tokens = tokenize(prompt)
        guard tokens.count + Self.maxResponseTokens <= Int(Self.contextTokens) else {
            throw RuntimeError.promptTooLong(tokens.count)
        }

        guard let grammar = llama_sampler_init_grammar(vocab, Self.jsonGrammar, "root") else {
            throw RuntimeError.loadFailed
        }
        defer { llama_sampler_free(grammar) }

        var start = 0
        while start < tokens.count {
            let count = min(Int(Self.batchTokens), tokens.count - start)
            let status = tokens.withUnsafeMutableBufferPointer { buffer in
                llama_decode(context, llama_batch_get_one(buffer.baseAddress! + start, Int32(count)))
            }
            guard status == 0 else { throw RuntimeError.decodeFailed(status) }
            start += count
        }

        var bytes: [UInt8] = []
        for _ in 0..<Self.maxResponseTokens {
            var token = greedyToken(grammar)
            llama_sampler_accept(grammar, token)
            if llama_vocab_is_eog(vocab, token) { break }
            bytes += piece(token)
            let status = llama_decode(context, llama_batch_get_one(&token, 1))
            guard status == 0 else { throw RuntimeError.decodeFailed(status) }
        }
        let response = Self.content(of: String(decoding: bytes, as: UTF8.self))
        guard !response.isEmpty else { throw RuntimeError.emptyResponse }
        return response
    }

    /// The highest-logit token the grammar allows. Checking every token of
    /// Gemma's 262k vocabulary against the grammar each step is slow, so the
    /// unconstrained choice is tried first, as llama-server does.
    private func greedyToken(_ grammar: UnsafeMutablePointer<llama_sampler>) -> llama_token {
        let vocabularySize = Int(llama_vocab_n_tokens(vocab))
        let logits = llama_get_logits_ith(context, -1)!
        var best = 0
        for index in 1..<vocabularySize where logits[index] > logits[best] {
            best = index
        }
        var candidate = llama_token_data(id: llama_token(best), logit: logits[best], p: 0)
        let allowed = withUnsafeMutablePointer(to: &candidate) { pointer -> Bool in
            var single = llama_token_data_array(data: pointer, size: 1, selected: -1, sorted: false)
            llama_sampler_apply(grammar, &single)
            return pointer.pointee.logit.isFinite
        }
        if allowed { return llama_token(best) }

        var candidates = (0..<vocabularySize).map {
            llama_token_data(id: llama_token($0), logit: logits[$0], p: 0)
        }
        return candidates.withUnsafeMutableBufferPointer { buffer -> llama_token in
            var all = llama_token_data_array(data: buffer.baseAddress, size: buffer.count, selected: -1, sorted: false)
            llama_sampler_apply(grammar, &all)
            var choice = all.data[0]
            for index in 1..<Int(all.size) where all.data[index].logit > choice.logit {
                choice = all.data[index]
            }
            return choice.id
        }
    }

    /// The JSON object inside the fence, as llama-server's parser returns it.
    static func content(of raw: String) -> String {
        var body = Substring(raw)
        if let thought = body.range(of: "<channel|>") {
            body = body[thought.upperBound...]
        }
        if let open = body.range(of: "```json"),
           let close = body.range(of: "```", options: .backwards),
           open.upperBound <= close.lowerBound {
            body = body[open.upperBound..<close.lowerBound]
        }
        return body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func tokenize(_ text: String) -> [llama_token] {
        let utf8Count = Int32(text.utf8.count)
        var tokens = [llama_token](repeating: 0, count: Int(utf8Count) + 2)
        var count = llama_tokenize(vocab, text, utf8Count, &tokens, Int32(tokens.count), true, true)
        if count < 0 {
            tokens = [llama_token](repeating: 0, count: Int(-count))
            count = llama_tokenize(vocab, text, utf8Count, &tokens, Int32(tokens.count), true, true)
        }
        return Array(tokens.prefix(Int(max(count, 0))))
    }

    private func piece(_ token: llama_token) -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 64)
        var length = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, true)
        if length < 0 {
            buffer = [CChar](repeating: 0, count: Int(-length))
            length = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, true)
        }
        return buffer.prefix(Int(max(length, 0))).map { UInt8(bitPattern: $0) }
    }
}

struct GemmaModelStore {
    static let modelFileName = "gemma-4-E2B-it-Q4_K_M.gguf"
    /// Earlier models whose multi-gigabyte files are deleted from the app group.
    static let retiredModelFileNames = ["gemma-4-E4B-it-Q4_K_M.gguf"]
    static let appGroup = "group.com.mistertea.grammarchecker"
    static let expectedBytes: Int64 = 3_106_738_272
    static let downloadURL = URL(
        string: "https://huggingface.co/unsloth/gemma-4-E2B-it-GGUF/resolve/"
            + "0314792d7f1f7e229411f620751375812bb9faf2/" + modelFileName
    )!

    static func appGroupContainer() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }

    /// The directory holding the app group, or nil when it is unavailable.
    var container: URL? = GemmaModelStore.appGroupContainer()
    var sourceURL = GemmaModelStore.downloadURL
    var requiredBytes = GemmaModelStore.expectedBytes
    var session = URLSession.shared

    func prepare() async throws -> URL {
        let fileManager = FileManager.default
        guard let container else {
            throw NSError(
                domain: "GemmaModelStore",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "The shared Grammar Checker app group is unavailable."
                ]
            )
        }
        let directory = container.appendingPathComponent(
            "Models",
            isDirectory: true
        )
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        for retired in Self.retiredModelFileNames {
            try? fileManager.removeItem(at: directory.appendingPathComponent(retired))
        }
        let destination = directory.appendingPathComponent(Self.modelFileName)
        if validModel(at: destination) {
            return destination
        }
        try? fileManager.removeItem(at: destination)
        let (temporary, response) = try await session.download(from: sourceURL)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? fileManager.removeItem(at: temporary)
            throw URLError(.badServerResponse)
        }
        try fileManager.moveItem(at: temporary, to: destination)
        guard validModel(at: destination) else {
            try? fileManager.removeItem(at: destination)
            throw NSError(
                domain: "GemmaModelStore",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "The Gemma 4 E2B download was incomplete."
                ]
            )
        }
        return destination
    }

    private func validModel(at url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(
            atPath: url.path
        ), let size = attributes[.size] as? NSNumber else {
            return false
        }
        return size.int64Value == requiredBytes
    }
}
