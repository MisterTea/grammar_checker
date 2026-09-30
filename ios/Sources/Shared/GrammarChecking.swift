import Foundation

@MainActor
protocol GrammarChecking: AnyObject {
    func initializeIfNeeded() async throws
    /// Runs every pass in order. `onCorrections` receives the spelling and
    /// grammar result before the style pass starts.
    func checkGrammar(
        _ input: String,
        onCorrections: (SuggestionResult) -> Void
    ) async throws -> SuggestionResult
}

extension GrammarChecking {
    func checkGrammar(_ input: String) async throws -> SuggestionResult {
        try await checkGrammar(input) { _ in }
    }
}

enum GrammarCheckers {
    /// The checker the app and keyboard use: Gemma, or in Debug builds the
    /// scripted checker when a UI test installed a script.
    @MainActor
    static func current() -> GrammarChecking {
        #if DEBUG
        if let scripted = ScriptedGrammarChecker.installed() { return scripted }
        #endif
        return GemmaGrammarChecker.shared
    }
}

#if DEBUG
/// Answers from a JSON script instead of the model, so UI tests are fast and
/// deterministic. The host app installs the script from its launch
/// environment into the app group, where the keyboard also finds it.
@MainActor
final class ScriptedGrammarChecker: GrammarChecking {
    struct Script: Codable {
        var rules: [Rule] = []
        var loadDelayMs: Int?
        var loadError: String?
    }

    struct Rule: Codable {
        /// "corrections" or "style"; nil matches both.
        var pass: String?
        var contains: String
        var edits: [Edit]?
        var error: String?
        var delayMs: Int?
    }

    struct Edit: Codable {
        var source: String
        var replacement: String
        var category: String
        var confidence: Double
        var rationale: String?
    }

    struct ScriptError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let environmentKey = "E2E_SCRIPT"
    static let fileName = "scripted-checker.json"

    private let scriptURL: URL
    private(set) var checkedTexts: [String] = []

    init(scriptURL: URL) {
        self.scriptURL = scriptURL
    }

    static func scriptURL(in container: URL? = GemmaModelStore.appGroupContainer()) -> URL? {
        container?.appendingPathComponent(fileName)
    }

    /// Writes the launch environment's script to the app group, or removes
    /// a previous one so later runs use the model.
    static func install(from environment: [String: String], container: URL? = GemmaModelStore.appGroupContainer()) {
        guard let url = scriptURL(in: container) else { return }
        if let script = environment[environmentKey] {
            try? Data(script.utf8).write(to: url, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func installed(container: URL? = GemmaModelStore.appGroupContainer()) -> ScriptedGrammarChecker? {
        guard let url = scriptURL(in: container), FileManager.default.fileExists(atPath: url.path) else { return nil }
        return ScriptedGrammarChecker(scriptURL: url)
    }

    func initializeIfNeeded() async throws {
        let script = try loadScript()
        if let delay = script.loadDelayMs { try await Task.sleep(for: .milliseconds(delay)) }
        if let error = script.loadError { throw ScriptError(message: error) }
    }

    func checkGrammar(
        _ input: String,
        onCorrections: (SuggestionResult) -> Void
    ) async throws -> SuggestionResult {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return SuggestionResult(text: input, outputs: []) }
        checkedTexts.append(text)
        var outputs: [(SuggestionPass, String)] = []
        for pass in SuggestionPass.allCases {
            let name = pass == .style ? "style" : "corrections"
            let rule = try loadScript().rules.first { ($0.pass == nil || $0.pass == name) && text.contains($0.contains) }
            if let delay = rule?.delayMs { try await Task.sleep(for: .milliseconds(delay)) }
            if let error = rule?.error { throw ScriptError(message: error) }
            let data = try JSONEncoder().encode(["edits": rule?.edits ?? []])
            outputs.append((pass, String(decoding: data, as: UTF8.self)))
            if pass == .corrections { onCorrections(SuggestionResult(text: text, outputs: outputs)) }
        }
        return SuggestionResult(text: text, outputs: outputs)
    }

    private func loadScript() throws -> Script {
        try JSONDecoder().decode(Script.self, from: Data(contentsOf: scriptURL))
    }
}
#endif
