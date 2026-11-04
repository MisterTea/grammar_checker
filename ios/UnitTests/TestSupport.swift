import XCTest
@testable import GrammarChecker

struct TestError: LocalizedError, Equatable {
    var message = "test failure"
    var errorDescription: String? { message }
}

struct EditSpec {
    var source: String
    var replacement: String
    var category = "spelling"
    var confidence = 0.99
    var rationale = "Misspelling"
    var start: Int?
}

func editsJSON(_ edits: [EditSpec]) -> String {
    let objects: [[String: Any]] = edits.map { edit in
        var object: [String: Any] = [
            "source": edit.source,
            "replacement": edit.replacement,
            "category": edit.category,
            "confidence": edit.confidence,
            "rationale": edit.rationale
        ]
        if let start = edit.start {
            object["start"] = start
            object["length"] = edit.source.utf16.count
        }
        return object
    }
    let data = try! JSONSerialization.data(withJSONObject: ["edits": objects], options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Replies per pass from closures; `styleGate` suspends the style pass
/// until `releaseStyle()` so tests can act mid-check.
@MainActor
final class FakeChecker: GrammarChecking {
    var initializeError: Error?
    var error: Error?
    var corrections: (String) -> [EditSpec] = { _ in [] }
    var style: (String) -> [EditSpec] = { _ in [] }
    var holdsStyle = false
    private(set) var checked: [String] = []
    private var styleContinuation: CheckedContinuation<Void, Never>?

    var isHoldingStyle: Bool { styleContinuation != nil }

    func initializeIfNeeded() async throws {
        if let initializeError { throw initializeError }
    }

    func checkGrammar(
        _ input: String,
        onCorrections: (SuggestionResult) -> Void
    ) async throws -> SuggestionResult {
        checked.append(input)
        if let error { throw error }
        let correctionJSON = editsJSON(corrections(input))
        var outputs: [(SuggestionPass, String)] = SuggestionPass.allCases
            .filter { $0 != .style }
            .map { ($0, correctionJSON) }
        onCorrections(SuggestionResult(text: input, outputs: outputs))
        if holdsStyle {
            await withCheckedContinuation { styleContinuation = $0 }
        }
        outputs.append((.style, editsJSON(style(input))))
        return SuggestionResult(text: input, outputs: outputs)
    }

    func releaseStyle() {
        styleContinuation?.resume()
        styleContinuation = nil
    }
}

/// A text field as `UITextDocumentProxy` exposes it: context around the
/// cursor, optionally limited to `window` characters on each side.
@MainActor
final class FakeDocument: TextDocument {
    var text: String
    var cursor: Int
    var window: Int?
    private(set) var deleteCount = 0

    init(_ text: String, window: Int? = nil) {
        self.text = text
        self.cursor = text.count
        self.window = window
    }

    private var characters: [Character] { Array(text) }

    var documentContextBeforeInput: String? {
        if consumeStaleRead() { return nil }
        let before = characters[..<cursor]
        let visible = window.map { before.suffix($0) } ?? before[...]
        return visible.isEmpty ? nil : String(visible)
    }

    var documentContextAfterInput: String? {
        if staleReads > 0 { return nil }
        let after = characters[cursor...]
        let visible = window.map { after.prefix($0) } ?? after[...]
        return visible.isEmpty ? nil : String(visible)
    }

    func adjustTextPosition(byCharacterOffset offset: Int) {
        cursor = min(max(0, cursor + offset), characters.count)
    }

    func deleteBackward() {
        deleteCount += 1
        guard cursor > 0 else { return }
        var chars = characters
        chars.remove(at: cursor - 1)
        text = String(chars)
        cursor -= 1
    }

    func insertText(_ inserted: String) {
        var chars = characters
        chars.insert(contentsOf: inserted, at: cursor)
        text = String(chars)
        cursor += inserted.count
        staleReads = emptyReadsAfterInsert
    }

    /// Reads of the context after `insertText` that still see an empty
    /// field, as the real proxy does until the host app catches up.
    var emptyReadsAfterInsert = 0
    private var staleReads = 0

    /// Makes the next read of the context see an empty field.
    func readEmptyOnce() { staleReads = 1 }

    private func consumeStaleRead() -> Bool {
        guard staleReads > 0 else { return false }
        staleReads -= 1
        return true
    }

    func replaceAll(_ newText: String) {
        text = newText
        cursor = newText.count
    }
}

extension XCTestCase {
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
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}
