import AppKit
import CryptoKit
import XCTest
@testable import GrammarChecker

/// A runtime whose replies come from a closure, recording every request.
final class ClosureRuntime: TextGenerating {
    struct Request: Equatable {
        let pass: SuggestionPass
        let text: String
    }

    var isReady = false
    var loadCount = 0
    var unloadCount = 0
    var loadError: Error?
    var loadDelay: Duration?
    private(set) var requests: [Request] = []
    private let requestsLock = NSLock()
    /// Grammar replies may be an edits envelope; it is applied to the text
    /// to make the rewrite the grammar pass expects.
    var respond: (Request) async throws -> String = { _ in #"{"edits":[]}"# }
    var approve: (Request) async throws -> Double = { _ in 1 }

    func load(modelURL: URL) async throws {
        loadCount += 1
        if let loadDelay { try await Task.sleep(for: loadDelay) }
        if let loadError { throw loadError }
        isReady = true
    }

    func generate(system: String, prompt: String) async throws -> String {
        let request = request(system: system, prompt: prompt)
        requestsLock.lock()
        requests.append(request)
        requestsLock.unlock()
        let output = try await respond(request)
        return request.pass == .grammar ? ScriptedRuntime.rewrite(request.text, applying: output) : output
    }

    func yesProbability(system: String, prompt: String, answer: String, question: String) async throws -> Double {
        try await approve(request(system: system, prompt: prompt))
    }

    private func request(system: String, prompt: String) -> Request {
        let pass = SuggestionPass.allCases.first { $0.system == system } ?? .grammar
        return Request(pass: pass, text: String(prompt.dropFirst(pass.prompt(for: "").count)))
    }

    func unload() {
        isReady = false
        unloadCount += 1
    }
}

final class ClosureSpellChecker: SpellingChecking {
    var respond: (String, Int?) -> [WritingSuggestion] = { _, _ in [] }

    func suggestions(in text: String, caret: Int?) -> [WritingSuggestion] {
        respond(text, caret)
    }
}

struct TestError: LocalizedError, Equatable {
    var message = "test failure"
    var errorDescription: String? { message }
}

func editsJSON(_ edits: [(source: String, replacement: String, category: String, confidence: Double, rationale: String)]) -> String {
    let objects = edits.map { edit in
        [
            "source": edit.source,
            "replacement": edit.replacement,
            "category": edit.category,
            "confidence": edit.confidence,
            "rationale": edit.rationale
        ] as [String: Any]
    }
    let data = try! JSONSerialization.data(withJSONObject: ["edits": objects], options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

/// Creates a temporary directory holding a stub model file whose checksum
/// the returned manager expects.
@MainActor
func makeModelManager(runtime: TextGenerating, contents: String = "hello") throws -> (ModelManager, URL) {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let data = Data(contents.utf8)
    try data.write(to: directory.appendingPathComponent("test.gguf"))
    let manager = ModelManager(
        runtime: runtime,
        storageDirectory: directory,
        sourceURL: URL(fileURLWithPath: "/unused"),
        expectedSHA256: sha256Hex(data),
        modelFileName: "test.gguf"
    )
    return (manager, directory)
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func suggestion(
    _ source: String,
    in text: String,
    to replacement: String,
    category: SuggestionCategory = .spelling,
    rationale: String = "Misspelling"
) -> WritingSuggestion {
    WritingSuggestion(
        start: text.utf16.distance(from: text.startIndex, to: text.range(of: source)!.lowerBound),
        length: source.utf16.count,
        source: source,
        replacement: replacement,
        category: category,
        confidence: 0.99,
        rationale: rationale
    )
}

@MainActor
final class FakeField: TextFieldElement {
    private var storedText: String?
    var text: String? {
        get {
            textReads += 1
            return storedText
        }
        set { storedText = newValue }
    }
    var isSupportedEditable = true
    var caretLocation: Int?
    var characterCountOverride: Int?
    var characterCountReads = 0
    var textReads = 0
    /// When false, `replaceSelection` fails; when `selectionLies` is true it
    /// reports success without changing the text.
    var acceptsSelectionReplace = true
    var selectionLies = false
    var acceptsSetText = true
    var hasBounds: (NSRange) -> Bool = { _ in true }
    private(set) var setTextCalls = 0

    init(_ text: String?) {
        storedText = text
    }

    func isSameElement(as other: TextFieldElement) -> Bool { other === self }

    var characterCount: Int? {
        characterCountReads += 1
        return characterCountOverride ?? storedText?.utf16.count
    }

    func bounds(for range: NSRange) -> CGRect? {
        guard hasBounds(range) else { return nil }
        return CGRect(x: 100 + range.location * 8, y: 200, width: max(1, range.length) * 8, height: 16)
    }

    func replaceSelection(_ range: NSRange, with replacement: String) -> Bool {
        replaceSelectionCalls += 1
        guard acceptsSelectionReplace else { return false }
        if !selectionLies, let current = storedText {
            storedText = (current as NSString).replacingCharacters(in: range, with: replacement)
        }
        return true
    }

    func setText(_ text: String) -> Bool {
        setTextCalls += 1
        guard acceptsSetText else { return false }
        self.text = text
        return true
    }

    func setCaret(_ location: Int) {
        caretLocation = location
    }

    var isWebContent = false
    var acceptsTyping = true
    private(set) var typed: [(NSRange, String)] = []
    private(set) var replaceSelectionCalls = 0

    func typeReplacement(_ range: NSRange, with replacement: String) -> Bool {
        guard acceptsTyping else { return false }
        typed.append((range, replacement))
        return true
    }

    /// Delivers the keystrokes from `typeReplacement`, as the app would later.
    func deliverTyping() {
        for (range, replacement) in typed.reversed() {
            storedText = (storedText.map { $0 as NSString })?.replacingCharacters(in: range, with: replacement)
        }
        typed.removeAll()
    }
}

@MainActor
final class FakeAccessibilityEnvironment: AccessibilityEnvironment {
    var isTrusted = true
    var frontmostApplication: pid_t? = 42
    private(set) var observedApplication: pid_t?
    var fields: [pid_t: TextFieldElement] = [:]
    private(set) var observedFields: [TextFieldElement] = []
    private(set) var onEvent: ((AccessibilityEvent) -> Void)?
    private(set) var stopCount = 0

    var bundleIdentifiers: [pid_t: String] = [42: "com.example.writer", 43: "com.example.other"]

    func bundleIdentifier(of application: pid_t) -> String? { bundleIdentifiers[application] }

    func focusedField(of application: pid_t) -> TextFieldElement? { fields[application] }

    func start(onEvent: @escaping (AccessibilityEvent) -> Void) {
        self.onEvent = onEvent
    }

    func stop() {
        stopCount += 1
        onEvent = nil
        observedApplication = nil
    }

    func observeApplication(_ pid: pid_t) {
        observedApplication = pid
    }

    func observe(_ field: TextFieldElement) {
        observedFields.append(field)
    }

    func send(_ event: AccessibilityEvent) {
        onEvent?(event)
    }
}

@MainActor
final class FakeOverlay: SuggestionOverlay {
    private(set) var shown: [(WritingSuggestion, CGRect)] = []
    private(set) var showCount = 0
    private(set) var clearCount = 0
    private var onAccept: ((WritingSuggestion) -> Void)?
    private var onDismiss: ((WritingSuggestion) -> Void)?

    var sources: [String] { shown.map(\.0.source) }

    func show(
        suggestions: [(WritingSuggestion, CGRect)],
        onAccept: @escaping (WritingSuggestion) -> Void,
        onDismiss: @escaping (WritingSuggestion) -> Void
    ) {
        shown = suggestions
        showCount += 1
        self.onAccept = onAccept
        self.onDismiss = onDismiss
    }

    func clear() {
        shown = []
        clearCount += 1
        onAccept = nil
        onDismiss = nil
    }

    func accept(_ source: String) {
        guard let match = shown.first(where: { $0.0.source == source }) else {
            return XCTFail("No suggestion shown for \(source); shown: \(sources)")
        }
        onAccept?(match.0)
    }

    func dismiss(_ source: String) {
        guard let match = shown.first(where: { $0.0.source == source }) else {
            return XCTFail("No suggestion shown for \(source); shown: \(sources)")
        }
        onDismiss?(match.0)
    }
}

extension XCTestCase {
    /// Spins the main run loop until `condition` holds or `timeout` passes.
    @MainActor
    func waitUntil(
        timeout: TimeInterval = 3,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting for condition", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
