import XCTest
@testable import GrammarChecker

final class StructuredSuggestionParserTests: XCTestCase {
    private func accepted(_ corrections: [EditSpec], style: [EditSpec] = [], in text: String) throws -> [TextEdit] {
        let correctionPasses = SuggestionPass.allCases.filter { $0 != .style }
        let outputs = correctionPasses.map { pass in
            (pass, editsJSON(corrections.filter { pass.admits(SuggestionCategory(rawValue: $0.category) ?? .spelling) }))
        } + [(.style, editsJSON(style))]
        return try StructuredSuggestionParser.accepted(outputs, in: text)
    }

    func testParsesFencedAndPlainJSON() throws {
        let plain = #"{"edits":[{"source":"Teh","replacement":"The","category":"spelling","confidence":0.99}]}"#
        XCTAssertEqual(try StructuredSuggestionParser.parse(plain).map(\.replacement), ["The"])
        XCTAssertEqual(try StructuredSuggestionParser.parse("```json\n\(plain)\n```").count, 1)
        let decoded = try XCTUnwrap(StructuredSuggestionParser.parse(plain).first)
        XCTAssertEqual(decoded.start, -1, "Missing offsets are located later")
        XCTAssertEqual(decoded.length, 3)
        XCTAssertEqual(decoded.rationale, "")
    }

    func testKeepsCompleteEditsFromTruncatedOutput() throws {
        let truncated = #"{"edits":[{"source":"a}","replacement":"b","category":"grammar","confidence":0.95},{"source":"c","replac"#
        XCTAssertEqual(try StructuredSuggestionParser.parse(truncated).map(\.source), ["a}"])
        XCTAssertNil(StructuredSuggestionParser.truncatedEditsPrefix(#"{"edits":[{"source":"a"#))
        XCTAssertThrowsError(try StructuredSuggestionParser.parse("not json"))
        XCTAssertEqual(
            StructuredSuggestionParser.truncatedEditsPrefix(#"{"edits":[{"source":"say \"hi\""},{"x"#),
            #"{"edits":[{"source":"say \"hi\""}]}"#
        )
    }

    func testAppliesThresholdsPerCategory() throws {
        let text = "Teh cat go home."
        let edits = try accepted([
            EditSpec(source: "Teh", replacement: "The", confidence: 0.97),
            EditSpec(source: "go", replacement: "goes", category: "grammar", confidence: 0.95)
        ], in: text)
        XCTAssertEqual(edits, [TextEdit(start: 8, source: "go", replacement: "goes")])
    }

    func testEachPassContributesOnlyItsCategories() throws {
        let text = "Teh cat sat due to the fact that it rained."
        let edits = try accepted(
            [EditSpec(source: "Teh", replacement: "The"),
             EditSpec(source: "due to the fact that", replacement: "because", category: "style", confidence: 0.95, rationale: "Concise")],
            style: [EditSpec(source: "cat", replacement: "dog"),
                    EditSpec(source: "sat due to the fact that", replacement: "sat because", category: "style",
                             confidence: 0.95, rationale: "More concise")],
            in: text
        )
        XCTAssertEqual(edits.map(\.source), ["Teh", "sat due to the fact that"])
    }

    func testCorrectionsClaimRangesBeforeStyle() throws {
        let text = "She go home due to the fact that it rained."
        let edits = try accepted(
            [EditSpec(source: "go home", replacement: "goes home", category: "grammar")],
            style: [EditSpec(source: "go home due to the fact that", replacement: "went home because", category: "style",
                             confidence: 0.99, rationale: "More concise")],
            in: text
        )
        XCTAssertEqual(edits.map(\.source), ["go home"])
    }

    func testStyleGateNeedsAMaterialReasonAndChange() throws {
        let text = "The quick fox jumped over the fence."
        XCTAssertTrue(try accepted([], style: [
            EditSpec(source: "quick", replacement: "rapid", category: "style", rationale: "Alternative word")
        ], in: text).isEmpty)
        XCTAssertTrue(try accepted([], style: [
            EditSpec(source: "quick", replacement: "rapid", category: "style", rationale: "Clearer tone")
        ], in: text).isEmpty, "A one-word synonym is not a structural change")
        XCTAssertEqual(try accepted([], style: [
            EditSpec(source: "jumped over the fence", replacement: "cleared the fence", category: "style",
                     rationale: "More direct")
        ], in: text).map(\.replacement), ["cleared the fence"])
        let long = String(repeating: "word ", count: 40)
        XCTAssertTrue(try accepted([], style: [
            EditSpec(source: long.trimmingCharacters(in: .whitespaces), replacement: "x", category: "style",
                     rationale: "More concise")
        ], in: long).isEmpty, "Edits longer than a third of the text are rejected")
    }

    func testLocatesEditsByDeclaredOffsetOrUniqueSource() throws {
        let text = "🙂 She go home."
        XCTAssertEqual(try accepted([EditSpec(source: "She go", replacement: "She goes", category: "grammar", start: 3)],
                                    in: text).map(\.start), [3])
        XCTAssertEqual(try accepted([EditSpec(source: "She go", replacement: "She goes", category: "grammar", start: 0)],
                                    in: text).map(\.start), [3], "A wrong offset is corrected by a unique match")
        XCTAssertTrue(try accepted([EditSpec(source: "the", replacement: "a", category: "grammar")],
                                   in: "the cat saw the dog.").isEmpty, "Ambiguous sources are rejected")
        let far = String(repeating: "x", count: 100) + " teh"
        XCTAssertTrue(try accepted([EditSpec(source: "teh", replacement: "the", start: 0)], in: far).isEmpty,
                      "A match far from the declared offset is rejected")
    }

    func testRejectsNoOpsEmptySourcesAndOverlaps() throws {
        let text = "I has apples."
        let edits = try accepted([
            EditSpec(source: "has", replacement: "has"),
            EditSpec(source: "", replacement: "x"),
            EditSpec(source: "has", replacement: "have", category: "grammar", start: 2),
            EditSpec(source: "as apples", replacement: "x", category: "grammar", start: 3),
            EditSpec(source: "missing", replacement: "x")
        ], in: text)
        XCTAssertEqual(edits, [TextEdit(start: 2, source: "has", replacement: "have")])
    }

    func testResultRevisesText() throws {
        let result = SuggestionResult(text: "Teh cat go home.", outputs: [
            (.spelling, editsJSON([EditSpec(source: "Teh", replacement: "The")])),
            (.grammar, editsJSON([EditSpec(source: "go", replacement: "goes", category: "grammar")]))
        ])
        XCTAssertEqual(try result.revised(), "The cat goes home.")
        XCTAssertEqual(try result.edits().count, 2)
    }

    func testPassesAndPrompts() {
        XCTAssertEqual(SuggestionPass.grammar.system, GrammarPrompt.grammar)
        XCTAssertEqual(SuggestionPass.punctuation.system, GrammarPrompt.punctuation)
        XCTAssertEqual(SuggestionPass.spelling.system, GrammarPrompt.spelling)
        XCTAssertEqual(SuggestionPass.style.system, GrammarPrompt.style)
        XCTAssertTrue(SuggestionPass.spelling.admits(.spelling))
        XCTAssertFalse(SuggestionPass.spelling.admits(.grammar))
        XCTAssertTrue(SuggestionPass.grammar.admits(.grammar))
        XCTAssertTrue(SuggestionPass.punctuation.admits(.punctuation))
        XCTAssertFalse(SuggestionPass.grammar.admits(.style))
        XCTAssertTrue(SuggestionPass.style.admits(.style))
        XCTAssertFalse(SuggestionPass.style.admits(.grammar))
        XCTAssertEqual(SuggestionPass.style.userPrompt(for: "Hi."), "Analyze this text:\nHi.")
    }
}

final class EditCarryoverTests: XCTestCase {
    private func edit(_ source: String, in text: String, to replacement: String = "x") -> TextEdit {
        TextEdit(
            start: text.utf16.distance(from: text.startIndex, to: text.range(of: source)!.lowerBound),
            source: source,
            replacement: replacement
        )
    }

    func testKeepsAndShiftsEditsTheChangeDidNotTouch() {
        let old = "Teh cat go to teh store."
        let new = "Teh cat goes to teh store."
        XCTAssertEqual(
            EditCarryover.carry([edit("Teh", in: old), edit("go", in: old), edit("teh", in: old)], from: old, to: new),
            [edit("Teh", in: new), edit("teh", in: new)]
        )
        XCTAssertEqual(EditCarryover.carry([edit("go", in: old)], from: old, to: old), [edit("go", in: old)])
    }

    func testDropsEditsTheChangeExtended() {
        let old = "She go home now."
        let go = edit("go", in: old)
        let home = edit("home", in: old)
        XCTAssertEqual(EditCarryover.carry([go, home], from: old, to: "She go homes now."), [go])
        XCTAssertEqual(EditCarryover.carry([go, home], from: old, to: "She go, home now."),
                       [go, TextEdit(start: home.start + 1, source: "home", replacement: "x")])
    }

    func testMergeAddsOnlyNonOverlappingEdits() {
        let text = "She go to teh store."
        let kept = edit("go", in: text, to: "goes")
        XCTAssertEqual(EditCarryover.merge([kept], [edit("She go", in: text), edit("teh", in: text)]),
                       [kept, edit("teh", in: text)])
    }

    func testApplyReplacesFromTheEnd() {
        let text = "Teh cat go home."
        XCTAssertEqual(EditCarryover.apply([edit("Teh", in: text, to: "The"), edit("go", in: text, to: "goes")], to: text),
                       "The cat goes home.")
        XCTAssertEqual(EditCarryover.apply([TextEdit(start: 99, source: "x", replacement: "y")], to: text), text)
        XCTAssertEqual(edit("go", in: text).range, NSRange(location: 8, length: 2))
    }

    func testEditsNextToEmojiAreDroppedWhenTheEmojiChanges() {
        let old = "🙂teh"
        let teh = edit("teh", in: old)
        XCTAssertTrue(EditCarryover.carry([teh], from: old, to: "😀teh").isEmpty)
    }
}

final class LlamaRuntimeFormattingTests: XCTestCase {
    func testChatPromptMatchesGemmaTemplate() {
        XCTAssertEqual(
            LlamaRuntime.chatPrompt(system: "S", user: "U"),
            "<|turn>system\nS<turn|>\n<|turn>user\nU<turn|>\n<|turn>model\n"
        )
    }

    func testContentExtractsTheFencedObject() {
        XCTAssertEqual(LlamaRuntime.content(of: "```json\n{\"edits\":[]}\n```"), #"{"edits":[]}"#)
        XCTAssertEqual(LlamaRuntime.content(of: "<|channel>thought hmm<channel|>```json {\"a\":1} ```"), #"{"a":1}"#)
        XCTAssertEqual(LlamaRuntime.content(of: "  {\"edits\":[]}  "), #"{"edits":[]}"#)
    }
}
