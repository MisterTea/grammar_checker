import Darwin
import XCTest
@testable import GrammarChecker

final class NativeSpellCheckerTests: XCTestCase {
    func testFindsDictionaryCorrectionWithUTF16Range() throws {
        let checker = NativeSpellChecker()
        let text = "🙂 She goes to the libary every day."
        let edit = try XCTUnwrap(
            checker.suggestions(in: text, caret: nil).first {
                $0.source == "libary"
            }
        )
        XCTAssertEqual(edit.replacement, "library")
        XCTAssertEqual(edit.start, 19)
        XCTAssertEqual(edit.category, .spelling)
    }

    func testSuppressesWordStillBeingTyped() {
        let checker = NativeSpellChecker()
        XCTAssertTrue(
            checker.suggestions(in: "libary", caret: 6).isEmpty
        )
    }
}

final class SuggestionEngineTests: XCTestCase {
    func testParsesFencedJSON() throws {
        let output = """
        ```json
        {"edits":[{"start":0,"length":3,"source":"Teh","replacement":"The","category":"spelling","confidence":0.99,"rationale":"Misspelling"}]}
        ```
        """
        let edits = try SuggestionParser.parse(output)
        XCTAssertEqual(edits.count, 1)
        XCTAssertEqual(edits[0].category, .spelling)
    }

    func testValidatesUTF16OffsetsAndSource() {
        let text = "🙂 She go home."
        let valid = WritingSuggestion(
            start: 3,
            length: 6,
            source: "She go",
            replacement: "She goes",
            category: .grammar,
            confidence: 0.95,
            rationale: "Subject-verb agreement"
        )
        let wrongOffset = WritingSuggestion(
            start: 2,
            length: 6,
            source: "She go",
            replacement: "She goes",
            category: .grammar,
            confidence: 0.95,
            rationale: "Subject-verb agreement"
        )
        XCTAssertEqual(SuggestionPolicy.accepted([valid, wrongOffset], in: text), [valid])
    }

    func testRejectsLowConfidenceAndOverlappingEdits() {
        let text = "I has apples."
        let accepted = WritingSuggestion(
            start: 2,
            length: 3,
            source: "has",
            replacement: "have",
            category: .grammar,
            confidence: 0.98,
            rationale: "Subject-verb agreement"
        )
        let overlap = WritingSuggestion(
            start: 2,
            length: 3,
            source: "has",
            replacement: "own",
            category: .style,
            confidence: 0.99,
            rationale: "More direct and concise"
        )
        let lowConfidence = WritingSuggestion(
            start: 6,
            length: 6,
            source: "apples",
            replacement: "fruit",
            category: .style,
            confidence: 0.7,
            rationale: "Clearer"
        )
        XCTAssertEqual(SuggestionPolicy.accepted([accepted, overlap, lowConfidence], in: text), [accepted])
    }

    func testConservativeStyleGateRejectsSynonymOnlyRewrite() {
        let text = "The quick fox jumped over the fence."
        let synonym = WritingSuggestion(
            start: 4,
            length: 5,
            source: "quick",
            replacement: "rapid",
            category: .style,
            confidence: 0.99,
            rationale: "An alternative word"
        )
        XCTAssertTrue(SuggestionPolicy.accepted([synonym], in: text).isEmpty)
    }

    func testConservativeStyleGateAllowsMaterialConcision() {
        let text = "Due to the fact that it rained, we stayed home."
        let concise = WritingSuggestion(
            start: 0,
            length: 20,
            source: "Due to the fact that",
            replacement: "Because",
            category: .style,
            confidence: 0.96,
            rationale: "Removes wordiness for concision"
        )
        XCTAssertEqual(SuggestionPolicy.accepted([concise], in: text), [concise])
    }

    func testLocatesOffsetlessEditByUniqueSource() throws {
        let text = "🙂 She go home."
        let edits = try SuggestionParser.parse(
            #"{"edits":[{"source":"She go","replacement":"She goes","category":"grammar","confidence":0.95,"rationale":"Fixes agreement."}]}"#
        )
        let accepted = SuggestionPolicy.accepted(edits, in: text)
        XCTAssertEqual(accepted.map(\.start), [3])
        XCTAssertEqual(accepted.map(\.length), [6])
    }

    func testRejectsOffsetlessEditWithAmbiguousSource() throws {
        let edits = try SuggestionParser.parse(
            #"{"edits":[{"source":"the","replacement":"a","category":"grammar","confidence":0.95,"rationale":"Fixes article."}]}"#
        )
        XCTAssertTrue(SuggestionPolicy.accepted(edits, in: "the cat saw the dog.").isEmpty)
    }

    func testChunksSentencesWithoutCrossingLines() {
        let long = String(repeating: "This sentence is filler text. ", count: 20)
        let text = "Teh cat sat. It was happy.\n\n\(long)"
        let chunks = TextChunker.chunks(of: text)
        XCTAssertEqual(chunks.first?.text, "Teh cat sat. It was happy.")
        XCTAssertEqual(chunks.first?.offset, 0)
        XCTAssertTrue(chunks.dropFirst().allSatisfy { $0.text.utf16.count <= TextChunker.targetLength })
        for chunk in chunks {
            let range = NSRange(location: chunk.offset, length: chunk.text.utf16.count)
            XCTAssertEqual((text as NSString).substring(with: range), chunk.text)
        }
    }

    func testAlreadyGoodTextHasNoFabricatedFallback() throws {
        let edits = try SuggestionParser.parse(#"{"edits":[]}"#)
        XCTAssertTrue(edits.isEmpty)
    }

    func testKeepsCompleteEditsFromTruncatedResponse() throws {
        let edits = try SuggestionParser.parse(
            #"{"edits":[{"source":"a}","replacement":"b","category":"grammar","confidence":0.95},{"source":"c","replacement":"d","category":"spelling","confidence":0.95},{"source":"e","replac"#
        )
        XCTAssertEqual(edits.map(\.source), ["a}", "c"])
        XCTAssertThrowsError(try SuggestionParser.parse(#"{"edits":[{"source":"e","rep"#))
    }
}

final class SuggestionCarryoverTests: XCTestCase {
    private func edit(_ source: String, in text: String, to replacement: String = "x") -> WritingSuggestion {
        WritingSuggestion(
            start: text.utf16.distance(from: text.startIndex, to: text.range(of: source)!.lowerBound),
            length: source.utf16.count,
            source: source,
            replacement: replacement,
            category: .spelling,
            confidence: 0.99,
            rationale: "Misspelling"
        )
    }

    func testAcceptingOneFixKeepsAndShiftsTheOthers() {
        let old = "Teh cat go to teh store."
        let new = "Teh cat goes to teh store."
        let carried = SuggestionCarryover.carry(
            [edit("Teh", in: old), edit("go", in: old), edit("teh", in: old)],
            from: old,
            to: new
        )
        XCTAssertEqual(carried, [edit("Teh", in: new), edit("teh", in: new)])
    }

    func testDropsSuggestionsTheEditTouchedOrExtended() {
        let old = "She go home now."
        let go = edit("go", in: old)
        let home = edit("home", in: old)
        XCTAssertEqual(SuggestionCarryover.carry([go, home], from: old, to: "She goes home now."), [home.shifted(by: 2)])
        XCTAssertEqual(SuggestionCarryover.carry([go, home], from: old, to: "She go homes now."), [go])
        XCTAssertEqual(SuggestionCarryover.carry([go, home], from: old, to: "She go, home now."), [go, home.shifted(by: 1)])
    }

    func testMergeAddsOnlyNonOverlappingFreshSuggestions() {
        let text = "She go to teh store."
        let kept = edit("go", in: text, to: "goes")
        let overlapping = edit("She go", in: text, to: "She goes")
        let fresh = edit("teh", in: text, to: "the")
        XCTAssertEqual(SuggestionCarryover.merge([kept], [overlapping, fresh]), [kept, fresh])
    }
}

@MainActor
final class SuggestionEngineCacheTests: XCTestCase {
    private func spelling() -> ClosureSpellChecker {
        let checker = ClosureSpellChecker()
        checker.respond = { text, caret in
            guard text.contains("Teh"), caret != 3 else { return [] }
            return [suggestion("Teh", in: text, to: "The")]
        }
        return checker
    }

    func testReusesCachedChunksAndShiftsOffsets() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("hello".utf8).write(to: directory.appendingPathComponent("test.gguf"))

        let runtime = MockRuntime()
        runtime.response = #"{"edits":[{"source":"Teh","replacement":"The","category":"spelling","confidence":0.99,"rationale":"Misspelling"}]}"#
        let manager = ModelManager(
            runtime: runtime,
            storageDirectory: directory,
            sourceURL: URL(fileURLWithPath: "/unused"),
            expectedSHA256: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
            modelFileName: "test.gguf"
        )
        await manager.prepare()
        let engine = SuggestionEngine(
            modelManager: manager,
            spellChecker: spelling()
        )

        let first = try await engine.suggestions(for: "Teh cat sat.")
        XCTAssertEqual(first.map(\.start), [0])
        XCTAssertEqual(
            runtime.prompts.count,
            SuggestionPass.correctionModelPasses.count + 1
        )

        let second = try await engine.suggestions(for: "Hello there.\nTeh cat sat.")
        XCTAssertEqual(
            runtime.prompts.count,
            2 * (SuggestionPass.correctionModelPasses.count + 1),
            "Only the new line should reach the model"
        )
        XCTAssertEqual(second.map(\.start), [13])
    }

    func testEachPassContributesOnlyItsCategories() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("hello".utf8).write(to: directory.appendingPathComponent("test.gguf"))

        let runtime = MockRuntime()
        runtime.response = #"{"edits":[{"source":"Teh","replacement":"The","category":"spelling","confidence":0.99,"rationale":"Misspelling"},{"source":"due to the fact that","replacement":"because","category":"style","confidence":0.95,"rationale":"Concision"}]}"#
        runtime.styleResponse = #"{"edits":[{"source":"Teh cat","replacement":"A cat","category":"grammar","confidence":0.99,"rationale":"Article"},{"source":"sat due to the fact that","replacement":"sat because","category":"style","confidence":0.95,"rationale":"Concision"}]}"#
        let manager = ModelManager(
            runtime: runtime,
            storageDirectory: directory,
            sourceURL: URL(fileURLWithPath: "/unused"),
            expectedSHA256: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
            modelFileName: "test.gguf"
        )
        await manager.prepare()
        let engine = SuggestionEngine(
            modelManager: manager,
            spellChecker: spelling()
        )

        let found = try await engine.suggestions(for: "Teh cat sat due to the fact that it rained.")
        XCTAssertEqual(found.map(\.category), [.spelling, .style])
        XCTAssertEqual(found.map(\.source), ["Teh", "sat due to the fact that"])
    }

    func testThePunctuationPassAddsACommaSpliceFix() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("hello".utf8).write(to: directory.appendingPathComponent("test.gguf"))

        let runtime = MockRuntime()
        runtime.response = #"{"edits":[{"source":"Teh","replacement":"The","category":"spelling","confidence":0.99,"rationale":"Misspelling"}]}"#
        runtime.punctuationResponse = #"{"edits":[{"source":", please","replacement":". Please","category":"punctuation","confidence":0.95,"rationale":"Comma splice joins two complete sentences."}]}"#
        let manager = ModelManager(
            runtime: runtime,
            storageDirectory: directory,
            sourceURL: URL(fileURLWithPath: "/unused"),
            expectedSHA256: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
            modelFileName: "test.gguf"
        )
        await manager.prepare()
        let engine = SuggestionEngine(
            modelManager: manager,
            spellChecker: spelling()
        )

        let found = try await engine.suggestions(for: "Teh TA has the exams, please visit him.")
        XCTAssertEqual(found.map(\.source), ["Teh", ", please"])
        XCTAssertEqual(found.map(\.replacement), ["The", ". Please"])
        XCTAssertEqual(found.map(\.category), [.spelling, .punctuation])
    }

    func testPassesRunTogetherAndStyleWaitsForTheEarlierPasses() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("hello".utf8).write(to: directory.appendingPathComponent("test.gguf"))

        let runtime = MockRuntime()
        runtime.delay = { system in
            system == SuggestionPrompt.style ? .milliseconds(80) : .milliseconds(10)
        }
        runtime.response = #"{"edits":[{"source":"Teh","replacement":"The","category":"spelling","confidence":0.99,"rationale":"Misspelling"}]}"#
        runtime.styleResponse = #"{"edits":[{"source":"due to the fact that","replacement":"because","category":"style","confidence":0.95,"rationale":"Concision"}]}"#
        let manager = ModelManager(
            runtime: runtime,
            storageDirectory: directory,
            sourceURL: URL(fileURLWithPath: "/unused"),
            expectedSHA256: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
            modelFileName: "test.gguf"
        )
        await manager.prepare()
        let engine = SuggestionEngine(
            modelManager: manager,
            spellChecker: spelling()
        )

        var snapshots: [[String]] = []
        let found = try await engine.suggestions(for: "Teh cat sat due to the fact that it rained.") { suggestions in
            snapshots.append(suggestions.map(\.source))
        }
        XCTAssertEqual(
            runtime.maxInFlight,
            SuggestionPass.correctionModelPasses.count
        )
        XCTAssertTrue(
            snapshots.contains { $0.contains("Teh") && !$0.contains("due to the fact that") },
            "Style appeared before the earlier passes: \(snapshots)"
        )
        XCTAssertEqual(found.map(\.source), ["Teh", "due to the fact that"])
    }
}

private final class MockRuntime: TextGenerating {
    var isReady = false
    var unloadCount = 0
    var response = #"{"edits":[]}"#
    var styleResponse = #"{"edits":[]}"#
    var punctuationResponse = #"{"edits":[]}"#
    var prompts: [String] = []
    var delay: (String) -> Duration = { _ in .zero }
    private(set) var maxInFlight = 0
    private var inFlight = 0
    private let flightLock = NSLock()

    func load(modelURL: URL) async throws {
        isReady = true
    }

    func generate(system: String, prompt: String) async throws -> String {
        flightLock.lock()
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        flightLock.unlock()
        defer {
            flightLock.lock()
            inFlight -= 1
            flightLock.unlock()
        }
        let wait = delay(system)
        if wait > .zero { try await Task.sleep(for: wait) }
        flightLock.lock()
        prompts.append(prompt)
        flightLock.unlock()
        guard prompt.contains("Teh") else { return #"{"edits":[]}"# }
        if system == SuggestionPrompt.punctuation { return punctuationResponse }
        return system == SuggestionPrompt.style ? styleResponse : response
    }

    func yesProbability(system: String, prompt: String, answer: String, question: String) async throws -> Double {
        1
    }

    func unload() {
        isReady = false
        unloadCount += 1
    }
}

final class LiveModelTests: XCTestCase {
    func testGemmaCorrectionStyleAndUnload() async throws {
        if ProcessInfo.processInfo.environment["GRAMMAR_CHECKER_SKIP_LIVE_TESTS"] == "1" {
            throw XCTSkip("Live model tests explicitly disabled.")
        }
        let model = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GrammarChecker")
            .appendingPathComponent(ModelManager.modelFileName)
        guard FileManager.default.fileExists(atPath: model.path) else {
            throw XCTSkip("Model is not downloaded.")
        }

        let runtime = LlamaServerRuntime(port: 39282)
        defer { runtime.unload() }
        try await runtime.load(modelURL: model)
        let pid = try XCTUnwrap(runtime.residentProcessIdentifier)
        XCTAssertEqual(kill(pid, 0), 0)

        let cases = [
            "The libary report is ready.",
            "She go to the store yesterday.",
            "This plan is pointless and you clearly didn't think it through.",
            "Hi Maria!  Zijun has the exams, please visit him during his next office hours.",
            "The report is clear and complete."
        ]
        for text in cases {
            var parsed = NativeSpellChecker().suggestions(
                in: text,
                caret: nil
            )
            parsed += try await GrammarRewrite.suggestions(
                for: text,
                generate: { try await runtime.generate(system: $0, prompt: $1) },
                approve: {
                    try await runtime.yesProbability(
                        system: $0, prompt: $1, answer: $2, question: SuggestionPrompt.grammarCheck
                    )
                }
            )
            for pass in SuggestionPass.correctionModelPasses + [.style] where pass != .grammar {
                let raw = try await runtime.generate(system: pass.system, prompt: pass.prompt(for: text))
                parsed += try pass.suggestions(from: raw, in: text)
            }
            let accepted = SuggestionPolicy.accepted(parsed, in: text)
            if text == "The report is clear and complete." {
                XCTAssertTrue(accepted.filter { $0.category == .style }.isEmpty)
            } else if text.hasPrefix("Hi Maria") {
                XCTAssertTrue(
                    accepted.contains { $0.category == .punctuation && $0.replacement.contains(". Please") },
                    "\(accepted)"
                )
            } else {
                XCTAssertFalse(accepted.isEmpty, "Expected a useful edit for: \(text)")
            }
        }

        runtime.unload()
        XCTAssertFalse(runtime.isReady)
        XCTAssertNotEqual(kill(pid, 0), 0, "The llama.cpp process should terminate and release model memory")
    }
}
