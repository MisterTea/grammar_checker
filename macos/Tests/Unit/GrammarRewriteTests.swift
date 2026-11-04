import XCTest
@testable import GrammarChecker

/// The same cases as `batch_checker/test_grammar_rewrite.py`.
final class GrammarRewriteTests: XCTestCase {
    private func edits(_ text: String, _ rewrite: String, misspelled: Set<String> = []) -> [[String]] {
        GrammarRewrite.edits(in: text, rewrite: rewrite, misspelled: misspelled.contains)
            .map { [$0.source, $0.replacement, String($0.start), String($0.length)] }
    }

    func testAChangedWordBecomesAnEdit() {
        XCTAssertEqual(edits("She go to the store yesterday.", "She went to the store yesterday."),
                       [["go", "went", "4", "2"]])
    }

    func testAnInsertionReplacesThePrecedingWord() {
        XCTAssertEqual(edits("I went store.", "I went to the store."), [["went", "went to the", "2", "4"]])
        XCTAssertEqual(edits("Dog barked.", "The dog barked."), [["Dog", "The dog", "0", "3"]])
    }

    func testADeletionRemovesTheSpaceBeforeIt() {
        XCTAssertEqual(edits("He has has gone.", "He has gone."), [[" has", "", "6", "4"]])
    }

    func testOffsetsAreUTF16() {
        XCTAssertEqual(edits("🙂 She go home.", "🙂 She goes home."), [["go", "goes", "7", "2"]])
    }

    func testPunctuationCapitalizationAndSpellingAreLeftToTheOtherPasses() {
        XCTAssertEqual(edits("Hi I wanted to say thanks.", "Hi, I wanted to say thanks."), [])
        XCTAssertEqual(edits("See you on monday.", "See you on Monday."), [])
        XCTAssertEqual(edits("The team recieved the notes.", "The team received the notes.", misspelled: ["recieved"]), [])
        XCTAssertEqual(edits("The team recieve the notes.", "The team received the notes."),
                       [["recieve", "received", "9", "7"]])
    }

    func testADissimilarRewriteIsIgnored() {
        XCTAssertEqual(edits("She go to the store.", "Sorry, I can't help with that."), [])
        XCTAssertEqual(edits("She go to the store.", ""), [])
    }

    func testCleanedKeepsTheFirstLineWithoutAnEchoedLabel() {
        XCTAssertEqual(GrammarRewrite.cleaned("Corrected: She goes.\nMore text"), "She goes.")
        XCTAssertEqual(GrammarRewrite.cleaned("  Text: She goes.  "), "She goes.")
    }

    @MainActor
    func testTheFollowUpGatesTheEditsAtTheCutoff() async throws {
        var asked: [String] = []
        func run(_ text: String, rewrite: String, approval: Double) async throws -> [String] {
            try await GrammarRewrite.suggestions(
                for: text,
                generate: { system, prompt in
                    XCTAssertEqual(system, SuggestionPrompt.grammarRewrite)
                    XCTAssertEqual(prompt, "Text: \(text)")
                    return rewrite
                },
                approve: { _, _, answer in
                    asked.append(answer)
                    return approval
                },
                misspelled: { _ in false }
            ).map(\.replacement)
        }
        let approved = try await run("She go home.", rewrite: "She goes home.", approval: GrammarRewrite.cutoff)
        XCTAssertEqual(approved, ["goes"])
        let rejected = try await run("She go home.", rewrite: "She goes home.", approval: 0.69)
        XCTAssertEqual(rejected, [])
        let unchanged = try await run("She goes home.", rewrite: "She goes home.", approval: 1)
        XCTAssertEqual(unchanged, [])
        XCTAssertEqual(asked, ["She goes home.", "She goes home."], "No follow-up without edits")
    }
}
