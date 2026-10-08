import Darwin
import XCTest
@testable import GrammarChecker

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
        let engine = SuggestionEngine(modelManager: manager)

        let first = try await engine.suggestions(for: "Teh cat sat.")
        XCTAssertEqual(first.map(\.start), [0])
        XCTAssertEqual(runtime.prompts.count, SuggestionPass.allCases.count)

        let second = try await engine.suggestions(for: "Hello there.\nTeh cat sat.")
        XCTAssertEqual(
            runtime.prompts.count,
            2 * SuggestionPass.allCases.count,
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
        let engine = SuggestionEngine(modelManager: manager)

        let found = try await engine.suggestions(for: "Teh cat sat due to the fact that it rained.")
        XCTAssertEqual(found.map(\.category), [.spelling, .style])
        XCTAssertEqual(found.map(\.source), ["Teh", "sat due to the fact that"])
    }

    func testTheSplicePassAddsACommaSpliceFix() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("hello".utf8).write(to: directory.appendingPathComponent("test.gguf"))

        let runtime = MockRuntime()
        runtime.response = #"{"edits":[{"source":"Teh","replacement":"The","category":"spelling","confidence":0.99,"rationale":"Misspelling"}]}"#
        runtime.spliceResponse = #"{"splices":["exams, please"]}"#
        let manager = ModelManager(
            runtime: runtime,
            storageDirectory: directory,
            sourceURL: URL(fileURLWithPath: "/unused"),
            expectedSHA256: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
            modelFileName: "test.gguf"
        )
        await manager.prepare()
        let engine = SuggestionEngine(modelManager: manager)

        let found = try await engine.suggestions(for: "Teh TA has the exams, please visit him.")
        XCTAssertEqual(found.map(\.source), ["Teh", ", please"])
        XCTAssertEqual(found.map(\.replacement), ["The", ". Please"])
    }
}

final class CommaSpliceParserTests: XCTestCase {
    private func fixes(_ text: String, _ splices: [String]) -> [String] {
        let output = String(decoding: try! JSONEncoder().encode(["splices": splices]), as: UTF8.self)
        return CommaSpliceParser.edits(from: output, in: text).map { edit in
            let range = Range(edit.range, in: text)!
            return text.replacingCharacters(in: range, with: edit.replacement)
        }
    }

    func testReplacesTheSplicingCommaWithAPeriod() {
        let text = "Hi Maria!  Zijun has the exams, please visit him during his next office hours."
        XCTAssertEqual(fixes(text, ["exams, please"]),
                       ["Hi Maria!  Zijun has the exams. Please visit him during his next office hours."])
        let edit = CommaSpliceParser.edits(from: #"{"splices":["exams, please"]}"#, in: text)[0]
        XCTAssertEqual(edit.category, .grammar)
        XCTAssertEqual(edit.source, ", please")
        XCTAssertEqual(edit.rationale, CommaSpliceParser.rationale)
        XCTAssertGreaterThanOrEqual(edit.confidence, 0.95)
    }

    func testAcceptsTheModelsLongerQuotesAndKeepsSpacing() {
        XCTAssertEqual(fixes("It was raining,  we stayed inside.", ["raining,  we stayed inside"]),
                       ["It was raining.  We stayed inside."])
        XCTAssertEqual(fixes("I sent it yesterday, i think it arrived.", ["sent it yesterday, i think"]),
                       ["I sent it yesterday. I think it arrived."])
    }

    func testRejectsCommasThatAreNotSplices() {
        XCTAssertEqual(fixes("I finished the draft, and Sam reviewed it.", ["draft, and"]), [], "Conjunction")
        XCTAssertEqual(fixes("When you arrive, please call me.", ["arrive, please"]), [], "Introductory clause")
        XCTAssertEqual(fixes("If it rains, we will stay inside.", ["rains, we"]), [], "Introductory clause")
        XCTAssertEqual(fixes("In my opinion, it is fine.", ["opinion, it"]), [], "Short introductory phrase")
        XCTAssertEqual(fixes("Sorry, I missed your call.", ["Sorry, I"]), [], "Interjection")
        XCTAssertEqual(fixes("Send the file, the agenda, and the notes.", ["file, the agenda"]), [], "List")
        XCTAssertEqual(fixes("Zijun has the exams, please visit.", ["tests, please"]), [], "Word not in the text")
    }

    func testIgnoresMalformedOutput() {
        XCTAssertTrue(CommaSpliceParser.edits(from: "not json", in: "a, b").isEmpty)
        XCTAssertTrue(CommaSpliceParser.edits(from: #"{"edits":[]}"#, in: "a, b").isEmpty)
        XCTAssertTrue(CommaSpliceParser.edits(from: #"{"splices":["no comma here"]}"#, in: "no comma here").isEmpty)
    }

    func testEachSpliceIsReportedOnce() {
        let text = "The server is down, we are on it, please wait."
        XCTAssertEqual(
            CommaSpliceParser.edits(from: #"{"splices":["down, we","down, we are","it, please"]}"#, in: text).map(\.source),
            [", we", ", please"]
        )
    }
}

private final class MockRuntime: TextGenerating {
    var isReady = false
    var unloadCount = 0
    var response = #"{"edits":[]}"#
    var styleResponse = #"{"edits":[]}"#
    var spliceResponse = #"{"splices":[]}"#
    var prompts: [String] = []

    func load(modelURL: URL) async throws {
        isReady = true
    }

    func generate(system: String, prompt: String) async throws -> String {
        prompts.append(prompt)
        guard prompt.contains("Teh") else { return #"{"edits":[]}"# }
        if system == SuggestionPrompt.splices { return spliceResponse }
        return system == SuggestionPrompt.style ? styleResponse : response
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
            "Teh report is ready.",
            "She go to the store yesterday.",
            "This plan is pointless and you clearly didn't think it through.",
            "Hi Maria!  Zijun has the exams, please visit him during his next office hours.",
            "The report is clear and complete."
        ]
        for text in cases {
            var parsed: [WritingSuggestion] = []
            for pass in SuggestionPass.allCases {
                let raw = try await runtime.generate(system: pass.system, prompt: SuggestionPrompt.user(text: text))
                parsed += try pass.suggestions(from: raw, in: text)
            }
            let accepted = SuggestionPolicy.accepted(parsed, in: text)
            if text == "The report is clear and complete." {
                XCTAssertTrue(accepted.filter { $0.category == .style }.isEmpty)
            } else if text.hasPrefix("Hi Maria") {
                XCTAssertTrue(accepted.contains { $0.source == ", please" && $0.replacement == ". Please" }, "\(accepted)")
            } else {
                XCTAssertFalse(accepted.isEmpty, "Expected a useful edit for: \(text)")
            }
        }

        runtime.unload()
        XCTAssertFalse(runtime.isReady)
        XCTAssertNotEqual(kill(pid, 0), 0, "The llama.cpp process should terminate and release model memory")
    }
}
