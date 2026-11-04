#if DEBUG
import AppKit
import CryptoKit

/// Debug-only hooks that let system tests drive the real app: a scripted
/// runtime can replace llama.cpp, and the overlay's state is mirrored to a
/// JSON file the test driver reads.
///
/// - `GRAMMAR_CHECKER_SCRIPT`: path to a `ScriptedRuntime.Script` JSON file,
///   reread on every request so tests can change replies mid-run. Without
///   it the downloaded model is used.
/// - `GRAMMAR_CHECKER_SCRIPT_LOG`: file that receives one line per request.
/// - `GRAMMAR_CHECKER_STATE_FILE`: file that receives the overlay state.
struct SystemTestConfiguration {
    static let defaultsSuite = "com.mistertea.grammarchecker.systemtests"

    let scriptURL: URL?
    let requestLogURL: URL?
    let stateURL: URL?

    init?(environment: [String: String] = ProcessInfo.processInfo.environment) {
        scriptURL = environment["GRAMMAR_CHECKER_SCRIPT"].map(URL.init(fileURLWithPath:))
        requestLogURL = environment["GRAMMAR_CHECKER_SCRIPT_LOG"].map(URL.init(fileURLWithPath:))
        stateURL = environment["GRAMMAR_CHECKER_STATE_FILE"].map(URL.init(fileURLWithPath:))
        guard scriptURL != nil || stateURL != nil else { return nil }
    }

    @MainActor
    func makeController() throws -> AppController {
        let modelManager = try scriptURL.map(makeScriptedModelManager) ?? ModelManager()
        let recorder = stateURL.map(SystemTestStateRecorder.init)
        let defaults = UserDefaults(suiteName: Self.defaultsSuite)!
        defaults.removePersistentDomain(forName: Self.defaultsSuite)
        let disabled = DisabledApplications(defaults: defaults)
        let overlayController = OverlayController()
        var overlay: SuggestionOverlay = overlayController
        if let recorder { overlay = RecordingOverlay(wrapping: overlay, recorder: recorder) }
        let coordinator = AccessibilityCoordinator(
            modelManager: modelManager,
            overlay: overlay,
            disabledApplications: disabled
        )

        var environment = AppEnvironment()
        environment.defaults = defaults
        environment.loginItem = InertLoginItem()
        environment.requestTrust = {}
        let controller = AppController(
            modelManager: modelManager,
            checking: coordinator,
            environment: environment,
            disabledApplications: disabled
        )
        overlayController.settingsMenu = { [weak controller] in controller?.cardSettingsMenu() }
        recorder?.observe(modelManager: modelManager, controller: controller)
        return controller
    }

    @MainActor
    private func makeScriptedModelManager(scriptURL: URL) throws -> ModelManager {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GrammarChecker-scripted-\(ProcessInfo.processInfo.processIdentifier)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stub = Data("scripted model".utf8)
        try stub.write(to: directory.appendingPathComponent("scripted.gguf"))
        return ModelManager(
            runtime: ScriptedRuntime(scriptURL: scriptURL, requestLogURL: requestLogURL),
            storageDirectory: directory,
            sourceURL: scriptURL,
            expectedSHA256: SHA256.hash(data: stub).map { String(format: "%02x", $0) }.joined(),
            modelFileName: "scripted.gguf"
        )
    }
}

private final class InertLoginItem: LoginItem {
    var isEnabled = false
    func register() throws { isEnabled = true }
    func unregister() throws { isEnabled = false }
}

/// Answers each request from the first rule whose pass matches and whose
/// `contains` text appears in the prompt; unmatched requests get no edits.
final class ScriptedRuntime: TextGenerating {
    struct Script: Codable {
        var rules: [Rule] = []
        var loadDelayMs: Int?
        var loadError: String?
    }

    struct Rule: Codable {
        /// "grammar", "punctuation", "spelling", or "style". "corrections"
        /// matches every pass except style, and nil matches every pass.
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

    private let scriptURL: URL
    private let requestLogURL: URL?
    private let logLock = NSLock()
    private(set) var isReady = false

    init(scriptURL: URL, requestLogURL: URL? = nil) {
        self.scriptURL = scriptURL
        self.requestLogURL = requestLogURL
    }

    func load(modelURL: URL) async throws {
        let script = try loadScript()
        if let delay = script.loadDelayMs { try await Task.sleep(for: .milliseconds(delay)) }
        if let error = script.loadError { throw ScriptError(message: error) }
        isReady = true
    }

    func generate(system: String, prompt: String) async throws -> String {
        guard isReady else { throw ScriptError(message: "scripted runtime is not loaded") }
        let pass = SuggestionPass.allCases.first { $0.system == system }?.name ?? "grammar"
        log("\(pass)\t\(prompt.replacingOccurrences(of: "\n", with: "\\n"))")
        let rule = try loadScript().rules.first { rule in
            let named = rule.pass == nil || rule.pass == pass || (rule.pass == "corrections" && pass != "style")
            return named && prompt.contains(rule.contains)
        }
        if let delay = rule?.delayMs { try await Task.sleep(for: .milliseconds(delay)) }
        if let error = rule?.error { throw ScriptError(message: error) }
        let data = try JSONEncoder().encode(["edits": rule?.edits ?? []])
        let output = String(decoding: data, as: UTF8.self)
        guard system == SuggestionPass.grammar.system else { return output }
        return Self.rewrite(String(prompt.dropFirst(GrammarRewrite.user("").count)), applying: output)
    }

    /// Scripted runtimes approve every rewrite.
    func yesProbability(system: String, prompt: String, answer: String, question: String) async throws -> Double {
        1
    }

    /// The grammar pass expects rewritten text: `output`'s edits applied to
    /// whole words of `text`, or `output` itself if it is not an edits envelope.
    static func rewrite(_ text: String, applying output: String) -> String {
        guard let edits = try? SuggestionParser.parse(output) else { return output }
        var rewritten = text
        for edit in edits {
            let word = #"(?<!\w)"# + NSRegularExpression.escapedPattern(for: edit.source) + #"(?!\w)"#
            if let range = rewritten.range(of: word, options: .regularExpression) {
                rewritten.replaceSubrange(range, with: edit.replacement)
            }
        }
        return rewritten
    }

    func unload() {
        isReady = false
    }

    private func loadScript() throws -> Script {
        try JSONDecoder().decode(Script.self, from: Data(contentsOf: scriptURL))
    }

    private func log(_ line: String) {
        guard let requestLogURL else { return }
        logLock.lock()
        defer { logLock.unlock() }
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: requestLogURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: requestLogURL)
        }
    }
}

/// Writes what the user can see: the underlines with their screen frames,
/// whether checking is enabled, and the model state.
@MainActor
final class SystemTestStateRecorder {
    struct Underline: Codable, Equatable {
        var source: String
        var replacement: String
        var category: String
        /// Accessibility (top-left origin) screen coordinates.
        var x, y, width, height: Double
    }

    struct State: Codable, Equatable {
        var underlines: [Underline] = []
        var enabled = false
        var trusted = false
        var modelState = ""
        var sequence = 0
    }

    private let url: URL
    private(set) var state = State()
    private var observer: NSObjectProtocol?
    private weak var controller: AppController?
    private weak var modelManager: ModelManager?

    init(url: URL) {
        self.url = url
        write()
    }

    func observe(modelManager: ModelManager, controller: AppController) {
        self.modelManager = modelManager
        self.controller = controller
        observer = NotificationCenter.default.addObserver(
            forName: .modelStateDidChange,
            object: modelManager,
            queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.refreshAppState() } }
        refreshAppState()
    }

    func refreshAppState() {
        state.enabled = controller?.enabled ?? false
        state.trusted = controller?.accessibilityTrusted ?? false
        state.modelState = modelManager?.state.description ?? ""
        write()
    }

    func record(_ suggestions: [(WritingSuggestion, CGRect)]) {
        state.underlines = suggestions.map { suggestion, rect in
            Underline(
                source: suggestion.source,
                replacement: suggestion.replacement,
                category: suggestion.category.rawValue,
                x: rect.minX, y: rect.minY, width: rect.width, height: rect.height
            )
        }
        refreshAppState()
    }

    private func write() {
        state.sequence += 1
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
        try? data.write(to: url, options: .atomic)
    }
}

@MainActor
final class RecordingOverlay: SuggestionOverlay {
    private let inner: SuggestionOverlay
    private let recorder: SystemTestStateRecorder

    init(wrapping inner: SuggestionOverlay, recorder: SystemTestStateRecorder) {
        self.inner = inner
        self.recorder = recorder
    }

    func show(
        suggestions: [(WritingSuggestion, CGRect)],
        onAccept: @escaping (WritingSuggestion) -> Void,
        onDismiss: @escaping (WritingSuggestion) -> Void
    ) {
        inner.show(suggestions: suggestions, onAccept: onAccept, onDismiss: onDismiss)
        recorder.record(suggestions)
    }

    func clear() {
        inner.clear()
        recorder.record([])
    }
}
#endif
