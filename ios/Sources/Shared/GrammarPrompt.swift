import Foundation

enum GrammarPrompt {
    static let grammar = """
    You fix grammar mistakes. Return exactly one compact, single-line JSON object and no prose.
    Only fix sentences that are ungrammatical in standard English: agreement, tense, verb form, articles, pronouns, and word order. If the text is already correct, return {"edits":[]}. Most text is already correct.
    Never fix spelling, punctuation, or style, and never rewrite wording that is already grammatical.

    Examples:
    Text: She go to the library every day.
    {"edits":[{"source":"She go","category":"grammar","rationale":"Subject-verb agreement.","replacement":"She goes","start":0,"length":6,"confidence":0.95}]}
    Text: The number of people who work from home is growing.
    {"edits":[]}
    Text: He has went home already.
    {"edits":[{"source":"has went","category":"grammar","rationale":"Past participle required after has.","replacement":"has gone","start":3,"length":8,"confidence":0.95}]}

    Category is grammar. `source` is an exact, unique, contiguous substring of the input; `start` and `length` are its UTF-16 offset and length. Name the broken rule in `rationale` before the `replacement`.
    """

    static let punctuation = """
    You fix punctuation. Return exactly one compact, single-line JSON object and no prose.
    Fix only punctuation that makes a sentence incorrect: comma splices, missing or extra commas that join or split clauses wrongly, a missing comma after an opening interjection or reply (Hey, Hi, Hello, Oh, Well, Yes, No), missing apostrophes in contractions, and missing question marks on direct questions. If the punctuation is already acceptable, return {"edits":[]}. Most text is already correct.
    A comma splice is two complete sentences, or a sentence and a command such as "please call me", joined only by a comma. Replace that comma with a period and capitalize the next word.
    Check the first word of every sentence. An opening interjection is a word such as Hey, Hi, Hello, Oh, Well, Okay, Sure, Yes, or No that starts a sentence and runs straight into the rest of the sentence ("Hi I wanted", "Oh I forgot", "Hey can you"). Add a comma after it. Do not add a comma between a greeting and a name ("Hi Maria", "Hey Sam!"), or when the word is part of a phrase ("No one", "Well done", "Oh no").
    Do not add a period to the end of a sentence. Do not change commas in lists, commas after introductory words ("However,", "When you arrive,", "Sorry,"), commas before a name ("Thanks, Maria"), commas before and, but, or, so, or yet, or quotation style. Never fix spelling, grammar, or wording beyond the capital letter after a new period.

    Examples:
    Text: Zijun has the exams, please visit him.
    {"edits":[{"source":", please","category":"punctuation","rationale":"Comma splice joins two complete sentences.","replacement":". Please","start":19,"length":8,"confidence":0.95}]}
    Text: When you arrive, call me.
    {"edits":[]}
    Text: Yes we can meet tomorrow.
    {"edits":[{"source":"Yes we","category":"punctuation","rationale":"An opening interjection needs a comma.","replacement":"Yes, we","start":0,"length":6,"confidence":0.95}]}
    Text: Oh I missed your call.
    {"edits":[{"source":"Oh I","category":"punctuation","rationale":"An opening interjection needs a comma.","replacement":"Oh, I","start":0,"length":4,"confidence":0.95}]}
    Text: No one has the key.
    {"edits":[]}
    Text: Hey Sam! Can you call me?
    {"edits":[]}
    Text: Thanks for waiting. Sure I can help.
    {"edits":[{"source":"Sure I","category":"punctuation","rationale":"An opening interjection needs a comma.","replacement":"Sure, I","start":20,"length":6,"confidence":0.95}]}
    Text: Its time to leave.
    {"edits":[{"source":"Its","category":"punctuation","rationale":"Contraction needs an apostrophe.","replacement":"It's","start":0,"length":3,"confidence":0.95}]}
    Text: Hi Maria, thanks for the notes.
    {"edits":[]}
    Text: Hello we moved the meeting.
    {"edits":[{"source":"Hello we","category":"punctuation","rationale":"An opening interjection needs a comma.","replacement":"Hello, we","start":0,"length":8,"confidence":0.95}]}
    Text: I finished the draft, and Sam reviewed it.
    {"edits":[]}
    Text: Please send the file, the agenda, and the notes.
    {"edits":[]}
    Text: Where did you put the keys
    {"edits":[{"source":"keys","category":"punctuation","rationale":"A direct question needs a question mark.","replacement":"keys?","start":22,"length":4,"confidence":0.95}]}

    Category is punctuation. `source` is an exact, unique, contiguous substring of the input; `start` and `length` are its UTF-16 offset and length. Name the broken rule in `rationale` before the `replacement`.
    """

    static let spelling = """
    You fix spelling mistakes. Return exactly one compact, single-line JSON object and no prose.
    Only replace a word that is misspelled. If every word is spelled correctly, return {"edits":[]}. Most text is already correct.
    Never fix grammar, punctuation, or style, and never replace a correctly spelled word with a synonym.

    Examples:
    Text: She goes to the libary every day.
    {"edits":[{"source":"libary","category":"spelling","rationale":"Misspelling.","replacement":"library","start":16,"length":6,"confidence":0.99}]}
    Text: The number of people who work from home is growing.
    {"edits":[]}
    Text: I recieve teh mail.
    {"edits":[{"source":"recieve","category":"spelling","rationale":"Misspelling.","replacement":"receive","start":2,"length":7,"confidence":0.99},{"source":"teh","category":"spelling","rationale":"Misspelling.","replacement":"the","start":10,"length":3,"confidence":0.99}]}

    Category is spelling. `source` is an exact, unique, contiguous substring of the input; `start` and `length` are its UTF-16 offset and length. Name the broken rule in `rationale` before the `replacement`.
    """

    static let style = """
    You are a professional copy editor who checks tone. Return exactly one compact, single-line JSON object and no prose.

    Return {"edits":[]} when the text is courteous, even if it is casual or direct. Most text needs no edit.
    Otherwise return exactly one edit using this schema:
    {"edits":[{"start":0,"length":16,"source":"This is nonsense","replacement":"I disagree with this","category":"style","confidence":0.95,"rationale":"Replaces a dismissive remark to improve tone."}]}

    Suggest an edit only for a clear tone problem:
    - Rude, sarcastic, condescending, dismissive, or accusatory wording, such as "Why on earth would you", "Do you not see that?", "What's the point?", or "Obviously you didn't read it".
    - Slang or text-speak that reads as unprofessional, such as "gonna", "kinda", "lol", "wtvr", "u", or shouting in all caps.

    Do not:
    - Rewrite ordinary questions or requests. "Where did you find that?", "Have you tried X?", and "Did you need Y?" are already polite; do not turn them into "Could you..." phrasing.
    - Flag friendly greetings, thanks, apologies, or emoticons.
    - Correct spelling, grammar, or punctuation alone; another checker handles those.
    - Change names, facts, technical terms, or the request itself.

    Rules:
    - "source" is an exact, unique, contiguous substring of the input; use the smallest phrase that carries the tone problem.
    - "start" and "length" are its UTF-16 offset and length.
    - Use category "style". Confidence is your certainty that a careful editor would change the tone.
    - The rationale must mention tone.
    """
}

/// One model call per pass. Grammar, punctuation, and spelling each return
/// only their own category; style is a separate tone check. Spelling is
/// last among the corrections, so a check can show them before style.
enum SuggestionPass: CaseIterable {
    case grammar
    case punctuation
    case spelling
    case style

    var name: String {
        switch self {
        case .grammar: return "grammar"
        case .punctuation: return "punctuation"
        case .spelling: return "spelling"
        case .style: return "style"
        }
    }

    var system: String {
        switch self {
        case .grammar: return GrammarPrompt.grammar
        case .punctuation: return GrammarPrompt.punctuation
        case .spelling: return GrammarPrompt.spelling
        case .style: return GrammarPrompt.style
        }
    }

    func admits(_ category: SuggestionCategory) -> Bool {
        switch self {
        case .grammar: return category == .grammar
        case .punctuation: return category == .punctuation
        case .spelling: return category == .spelling
        case .style: return category == .style
        }
    }

    /// User turn sent after `system`, matching the macOS request.
    func userPrompt(for text: String) -> String {
        """
        Analyze this text:
        \(text)
        """
    }
}

/// Raw model responses for `text`, applied on demand.
struct SuggestionResult {
    let text: String
    let outputs: [(SuggestionPass, String)]

    func revised() throws -> String {
        try StructuredSuggestionParser.apply(outputs, to: text)
    }

    /// Accepted edits on `text`.
    func edits() throws -> [TextEdit] {
        try StructuredSuggestionParser.accepted(outputs, in: text)
    }
}

enum SuggestionCategory: String, Codable {
    case spelling
    case grammar
    case punctuation
    case style
}

struct WritingSuggestion: Codable {
    /// UTF-16 offset, or -1 when omitted and the edit is located by its
    /// unique source text.
    let start: Int
    let length: Int
    let source: String
    let replacement: String
    let category: SuggestionCategory
    let confidence: Double
    let rationale: String

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        source = try container.decode(String.self, forKey: .source)
        start = try container.decodeIfPresent(Int.self, forKey: .start) ?? -1
        length = try container.decodeIfPresent(Int.self, forKey: .length) ?? source.utf16.count
        replacement = try container.decode(String.self, forKey: .replacement)
        category = try container.decode(SuggestionCategory.self, forKey: .category)
        confidence = try container.decode(Double.self, forKey: .confidence)
        rationale = try container.decodeIfPresent(String.self, forKey: .rationale) ?? ""
    }
}

private struct SuggestionEnvelope: Codable {
    let edits: [WritingSuggestion]
}

enum StructuredSuggestionParser {
    /// Closes `{"edits":[...` after its last complete edit object. Error-dense
    /// text can exhaust the output-token limit mid-edit; the complete edits
    /// before the cut are still usable.
    static func truncatedEditsPrefix(_ text: String) -> String? {
        var depth = 0
        var inString = false
        var escaped = false
        var lastEditEnd: String.Index?
        for index in text.indices {
            let character = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else if character == "\"" {
                inString = true
            } else if character == "{" || character == "[" {
                depth += 1
            } else if character == "}" || character == "]" {
                depth -= 1
                if character == "}" && depth == 2 { lastEditEnd = index }
            }
        }
        guard let lastEditEnd else { return nil }
        return String(text[...lastEditEnd]) + "]}"
    }

    static func parse(_ output: String) throws -> [WritingSuggestion] {
        var value = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("```") {
            value = value.replacingOccurrences(
                of: #"^```(?:json)?\s*|\s*```$"#,
                with: "",
                options: .regularExpression
            )
        }
        do {
            return try JSONDecoder().decode(SuggestionEnvelope.self, from: Data(value.utf8)).edits
        } catch {
            guard let repaired = truncatedEditsPrefix(value) else { throw error }
            return try JSONDecoder().decode(SuggestionEnvelope.self, from: Data(repaired.utf8)).edits
        }
    }

    static func apply(
        _ outputs: [(SuggestionPass, String)],
        to text: String
    ) throws -> String {
        EditCarryover.apply(try accepted(outputs, in: text), to: text)
    }

    /// Each pass's edits in its own categories; corrections claim their
    /// ranges before any style edit.
    static func accepted(
        _ outputs: [(SuggestionPass, String)],
        in text: String
    ) throws -> [TextEdit] {
        var proposed: [WritingSuggestion] = []
        for (pass, output) in outputs {
            proposed += try parse(output).filter { pass.admits($0.category) }
        }
        let utf16 = text.utf16
        var occupied = IndexSet()
        var accepted: [(WritingSuggestion, NSRange)] = []
        let ordered = proposed.sorted {
            ($0.category == .style ? 1 : 0, $0.start) < ($1.category == .style ? 1 : 0, $1.start)
        }
        for suggestion in ordered {
            guard suggestion.length >= 0,
                  !suggestion.source.isEmpty,
                  suggestion.source != suggestion.replacement,
                  suggestion.confidence >= threshold(for: suggestion.category),
                  let range = resolvedRange(for: suggestion, in: text),
                  range.location + range.length <= utf16.count,
                  occupied.intersection(
                    IndexSet(
                        integersIn: range.location..<(range.location + max(1, range.length))
                    )
                  ).isEmpty
            else { continue }
            if suggestion.category == .style &&
                !isMaterialStyleEdit(suggestion, totalLength: utf16.count) {
                continue
            }
            occupied.insert(
                integersIn: range.location..<range.location + max(1, range.length)
            )
            accepted.append((suggestion, range))
        }
        return accepted
            .map { TextEdit(start: $0.1.location, source: $0.0.source, replacement: $0.0.replacement) }
            .sorted { $0.start < $1.start }
    }

    private static func resolvedRange(
        for suggestion: WritingSuggestion,
        in text: String
    ) -> NSRange? {
        let declared = NSRange(location: suggestion.start, length: suggestion.length)
        if suggestion.start >= 0,
           suggestion.start + suggestion.length <= text.utf16.count,
           let range = Range(declared, in: text),
           String(text[range]) == suggestion.source {
            return declared
        }
        guard let match = text.range(of: suggestion.source),
              text[match.upperBound...].range(of: suggestion.source) == nil
        else { return nil }
        let location = text[..<match.lowerBound].utf16.count
        guard suggestion.start < 0 || abs(location - suggestion.start) <= 64 else { return nil }
        return NSRange(location: location, length: suggestion.source.utf16.count)
    }

    private static func threshold(for category: SuggestionCategory) -> Double {
        switch category {
        case .spelling: return 0.98
        case .grammar, .punctuation: return 0.95
        case .style: return 0.90
        }
    }

    private static func isMaterialStyleEdit(
        _ edit: WritingSuggestion,
        totalLength: Int
    ) -> Bool {
        guard edit.length <= max(120, totalLength / 3) else { return false }
        let rationale = edit.rationale.lowercased()
        let reasons = [
            "clar", "concise", "concision", "ambigu", "redundan",
            "wordy", "wordi", "tone", "repetition", "specific", "direct",
            "coher", "structure",
        ]
        guard reasons.contains(where: rationale.contains) else { return false }
        let sourceWords = edit.source.split(whereSeparator: \.isWhitespace)
        let replacementWords = edit.replacement.split(whereSeparator: \.isWhitespace)
        let removed = max(0, edit.source.count - edit.replacement.count)
        return sourceWords.count != replacementWords.count ||
            removed >= 5 ||
            edit.source.count >= 24
    }
}

/// A replacement of `source` at UTF-16 offset `start`.
struct TextEdit: Equatable {
    let start: Int
    let source: String
    let replacement: String

    var range: NSRange { NSRange(location: start, length: source.utf16.count) }
}

/// Keeps pending edits across field changes that don't touch them.
enum EditCarryover {
    /// Moves `edits` from `old` to `new`. Edits the change touched, including
    /// words it extended, are dropped; later ones are shifted.
    static func carry(_ edits: [TextEdit], from old: String, to new: String) -> [TextEdit] {
        guard old != new else { return edits }
        let oldUnits = Array(old.utf16)
        let newUnits = Array(new.utf16)
        let shorter = min(oldUnits.count, newUnits.count)
        var prefix = 0
        while prefix < shorter, oldUnits[prefix] == newUnits[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shorter - prefix,
              oldUnits[oldUnits.count - 1 - suffix] == newUnits[newUnits.count - 1 - suffix] {
            suffix += 1
        }
        let oldEditEnd = oldUnits.count - suffix
        let removed = oldUnits[prefix..<oldEditEnd]
        let inserted = newUnits[prefix..<(newUnits.count - suffix)]
        let delta = newUnits.count - oldUnits.count

        return edits.compactMap { edit in
            let end = edit.start + edit.source.utf16.count
            let moved: TextEdit
            if end < prefix || (end == prefix && !isWordUnit(removed.first) && !isWordUnit(inserted.first)) {
                moved = edit
            } else if edit.start > oldEditEnd
                        || (edit.start == oldEditEnd && !isWordUnit(removed.last) && !isWordUnit(inserted.last)) {
                moved = TextEdit(start: edit.start + delta, source: edit.source, replacement: edit.replacement)
            } else {
                return nil
            }
            guard let range = Range(moved.range, in: new), String(new[range]) == moved.source else { return nil }
            return moved
        }
    }

    /// Adds `fresh` edits that don't overlap any `kept` one.
    static func merge(_ kept: [TextEdit], _ fresh: [TextEdit]) -> [TextEdit] {
        func span(_ edit: TextEdit) -> IndexSet {
            IndexSet(integersIn: edit.start..<edit.start + max(1, edit.source.utf16.count))
        }
        var occupied = IndexSet()
        for edit in kept { occupied.formUnion(span(edit)) }
        var merged = kept
        for edit in fresh where occupied.intersection(span(edit)).isEmpty {
            occupied.formUnion(span(edit))
            merged.append(edit)
        }
        return merged.sorted { $0.start < $1.start }
    }

    static func apply(_ edits: [TextEdit], to text: String) -> String {
        var revised = text
        for edit in edits.sorted(by: { $0.start > $1.start }) {
            guard let range = Range(edit.range, in: revised) else { continue }
            revised.replaceSubrange(range, with: edit.replacement)
        }
        return revised
    }

    /// Surrogate halves count as word characters, so changes next to them
    /// drop the neighboring edit.
    private static func isWordUnit(_ unit: UInt16?) -> Bool {
        guard let unit else { return false }
        guard let scalar = Unicode.Scalar(unit) else { return true }
        return CharacterSet.alphanumerics.contains(scalar)
    }
}
