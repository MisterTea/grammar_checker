import Foundation

enum SuggestionCategory: String, Codable, CaseIterable {
    case spelling
    case grammar
    case punctuation
    case style

    var isCorrection: Bool { self != .style }
}

struct WritingSuggestion: Codable, Equatable, Identifiable {
    /// UTF-16 offset, or -1 when the model omitted it and the edit must be
    /// located by its unique source text.
    let start: Int
    let length: Int
    let source: String
    let replacement: String
    let category: SuggestionCategory
    let confidence: Double
    let rationale: String

    init(
        start: Int,
        length: Int,
        source: String,
        replacement: String,
        category: SuggestionCategory,
        confidence: Double,
        rationale: String
    ) {
        self.start = start
        self.length = length
        self.source = source
        self.replacement = replacement
        self.category = category
        self.confidence = confidence
        self.rationale = rationale
    }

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

    var id: String {
        "\(start):\(length):\(source):\(replacement):\(category.rawValue)"
    }

    var range: NSRange { NSRange(location: start, length: length) }

    func shifted(by offset: Int) -> WritingSuggestion {
        WritingSuggestion(
            start: start + offset,
            length: length,
            source: source,
            replacement: replacement,
            category: category,
            confidence: confidence,
            rationale: rationale
        )
    }
}

private struct SuggestionEnvelope: Codable {
    let edits: [WritingSuggestion]
}

enum SuggestionPrompt {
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

    /// The macOS grammar pass rewrites the text (`GrammarRewrite`); `grammar`
    /// is kept for the other platforms' structured pass.
    static let grammarRewrite = """
    You proofread web text. Return the text with only clear errors fixed, and nothing else.
    Fix misspellings, wrong word forms, subject-verb agreement, wrong verb tense, wrong or missing articles and prepositions, and missing apostrophes.
    Keep everything else exactly as written: capitalization (titles, product names, and capitalized words stay capitalized), quotation marks, brackets, dashes, hyphens, numbers, and commas. Do not rephrase, reorder, shorten, or improve style. Informal wording, fragments, headings, and lists are fine. Most text is already correct; if it has no clear error, return it exactly as given.

    Text: Perhaps, just perhaps, because this is the early wave of this release.
    Perhaps, just perhaps, because this is the early wave of this release.
    Text: A typical "Broadway" style musical with a large cast of treasure hunters who are eluding the bandits.
    A typical "Broadway" style musical with a large cast of treasure hunters who are eluding bandits.
    Text: You're fully operational in as little as three days and only three clicks away from unlimited learning options for you and your team.
    You're fully operational in as little as three days and only three clicks away from unlimited learning options for you and your team.
    Text: At 50-55 MPH one tire tread separated causing the car to skid slightly but was kept under control.
    At 50-55 MPH one tire tread separated, causing the car to skid slightly but was kept under control.
    Text: This article is rife with inaccuracies and generalizations.
    This article is rife with inaccuracies and generalizations.
    Text: Though they, themselves, soon start dropping like flies, as rumors spread on the suspicious whispers of the people.
    Though they themselves soon start dropping like flies, as rumors spread on the suspicious whispers of the people.
    Text: He's tired after his German lesson.
    He's tired after his German lesson.
    Text: Actively solicit funds for both annual operating budgets and endowments to support future operation and growth of Jewish Life.
    Actively solicit funds for both annual operating budgets and endowments to support the future operation and growth of Jewish Life.
    Text: They come in a wide variety of fun colors and designs and may be decorated with your child's favorite movie or cartoon character.
    They come in a wide variety of fun colors and designs and may be decorated with your child's favorite movie or cartoon character.
    Text: After the primary education he go to school of nearby city for high school.
    After primary education he went to school in a nearby city for high school.
    Text: The waiter appears with a suitably tailored menu and can advise caution in the preparation of his food.
    The waiter appears with a suitably tailored menu and can advise caution in the preparation of his food.
    Text: We'll be available to assist you.
    We're available to assist you.
    """

    static let grammarCheck = """
    Is your rewritten text actually better than the original? Answer Yes only if it fixes a clear error; No if the changes are only style, preference, capitalization, or optional punctuation. Answer Yes or No.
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

    static func user(text: String) -> String {
        return """
        Analyze this text:
        \(text)
        """
    }
}

/// One model call per chunk and pass (grammar adds a follow-up question).
/// Grammar, punctuation, and spelling each return only their own category;
/// style is a separate tone check.
/// Spelling is last among the corrections, so a check can show every
/// correction before the style pass finishes.
enum SuggestionPass: CaseIterable {
    case grammar
    case punctuation
    case spelling
    case style

    /// Spelling is handled by NSSpellChecker in the macOS app. Keeping the
    /// spelling prompt here preserves parser and cross-platform prompt parity,
    /// but it is no longer sent to the local LLM.
    static let correctionModelPasses: [SuggestionPass] = [.grammar, .punctuation]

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
        case .grammar: return SuggestionPrompt.grammarRewrite
        case .punctuation: return SuggestionPrompt.punctuation
        case .spelling: return SuggestionPrompt.spelling
        case .style: return SuggestionPrompt.style
        }
    }

    /// Grammar answers with rewritten text; the other passes with JSON edits.
    var returnsJSON: Bool { self != .grammar }

    func prompt(for text: String) -> String {
        self == .grammar ? GrammarRewrite.user(text) : SuggestionPrompt.user(text: text)
    }

    func admits(_ category: SuggestionCategory) -> Bool {
        switch self {
        case .grammar: return category == .grammar
        case .punctuation: return category == .punctuation
        case .spelling: return category == .spelling
        case .style: return category == .style
        }
    }

    func suggestions(from output: String, in _: String) throws -> [WritingSuggestion] {
        try SuggestionParser.parse(output).filter { admits($0.category) }
    }
}

enum SuggestionParser {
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
}

enum SuggestionPolicy {
    static func accepted(_ suggestions: [WritingSuggestion], in text: String) -> [WritingSuggestion] {
        let utf16 = text.utf16
        var accepted: [WritingSuggestion] = []
        var occupied = IndexSet()

        // Corrections claim their ranges before any style edit.
        let ordered = suggestions.sorted {
            ($0.category.isCorrection ? 0 : 1, $0.start) < ($1.category.isCorrection ? 0 : 1, $1.start)
        }
        for rawSuggestion in ordered {
            guard let suggestion = rebased(rawSuggestion, in: text) else { continue }
            guard suggestion.start >= 0,
                  suggestion.length >= 0,
                  suggestion.start + suggestion.length <= utf16.count,
                  !suggestion.source.isEmpty,
                  suggestion.source != suggestion.replacement,
                  suggestion.confidence >= threshold(for: suggestion.category)
            else { continue }

            let range = NSRange(location: suggestion.start, length: suggestion.length)
            guard let swiftRange = Range(range, in: text),
                  String(text[swiftRange]) == suggestion.source,
                  occupied.intersection(IndexSet(integersIn: range.location..<range.location + max(1, range.length))).isEmpty
            else { continue }

            if suggestion.category == .style && !isMaterialStyleEdit(suggestion, totalLength: utf16.count) {
                continue
            }

            occupied.insert(integersIn: range.location..<range.location + max(1, range.length))
            accepted.append(suggestion)
        }
        return accepted.sorted { $0.start < $1.start }
    }

    private static func rebased(_ suggestion: WritingSuggestion, in text: String) -> WritingSuggestion? {
        let declared = NSRange(location: suggestion.start, length: suggestion.length)
        if suggestion.start >= 0, suggestion.length >= 0,
           suggestion.start + suggestion.length <= text.utf16.count,
           let range = Range(declared, in: text), String(text[range]) == suggestion.source {
            return suggestion
        }

        guard let match = text.range(of: suggestion.source),
              text[match.upperBound...].range(of: suggestion.source) == nil
        else { return nil }
        let utf16Start = text[..<match.lowerBound].utf16.count
        guard suggestion.start < 0 || abs(utf16Start - suggestion.start) <= 64 else { return nil }
        return WritingSuggestion(
            start: utf16Start,
            length: suggestion.source.utf16.count,
            source: suggestion.source,
            replacement: suggestion.replacement,
            category: suggestion.category,
            confidence: suggestion.confidence,
            rationale: suggestion.rationale
        )
    }

    private static func threshold(for category: SuggestionCategory) -> Double {
        switch category {
        case .spelling: return 0.98
        case .grammar, .punctuation: return 0.95
        case .style: return 0.90
        }
    }

    private static func isMaterialStyleEdit(_ edit: WritingSuggestion, totalLength: Int) -> Bool {
        guard edit.length <= max(120, totalLength / 3) else { return false }
        let rationale = edit.rationale.lowercased()
        let materialReasons = [
            "clar", "concise", "concision", "ambigu", "redundan",
            "wordy", "wordi", "tone", "repetition", "specific", "direct",
            "coher", "structure"
        ]
        guard materialReasons.contains(where: rationale.contains) else { return false }

        let sourceWords = edit.source.split(whereSeparator: \.isWhitespace)
        let replacementWords = edit.replacement.split(whereSeparator: \.isWhitespace)
        let removedCharacters = max(0, edit.source.count - edit.replacement.count)
        let structuralChange = sourceWords.count != replacementWords.count || removedCharacters >= 5
        return structuralChange || edit.source.count >= 24
    }
}

/// Keeps suggestions on screen across edits that don't touch them.
enum SuggestionCarryover {
    /// Moves `suggestions` from `old` to `new`. Suggestions the edit touched,
    /// including words it extended, are dropped; later ones are shifted.
    static func carry(_ suggestions: [WritingSuggestion], from old: String, to new: String) -> [WritingSuggestion] {
        guard old != new else { return suggestions }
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

        return suggestions.compactMap { suggestion in
            let end = suggestion.start + suggestion.length
            let moved: WritingSuggestion
            if end < prefix || (end == prefix && !isWordUnit(removed.first) && !isWordUnit(inserted.first)) {
                moved = suggestion
            } else if suggestion.start > oldEditEnd
                        || (suggestion.start == oldEditEnd && !isWordUnit(removed.last) && !isWordUnit(inserted.last)) {
                moved = suggestion.shifted(by: delta)
            } else {
                return nil
            }
            guard let range = Range(moved.range, in: new), String(new[range]) == moved.source else { return nil }
            return moved
        }
    }

    /// Adds `fresh` suggestions that don't overlap any `kept` one.
    static func merge(_ kept: [WritingSuggestion], _ fresh: [WritingSuggestion]) -> [WritingSuggestion] {
        func span(_ suggestion: WritingSuggestion) -> IndexSet {
            IndexSet(integersIn: suggestion.start..<suggestion.start + max(1, suggestion.length))
        }
        var occupied = IndexSet()
        for suggestion in kept { occupied.formUnion(span(suggestion)) }
        var merged = kept
        for suggestion in fresh where occupied.intersection(span(suggestion)).isEmpty {
            occupied.formUnion(span(suggestion))
            merged.append(suggestion)
        }
        return merged.sorted { $0.start < $1.start }
    }

    /// Surrogate halves count as word characters, so edits next to them drop
    /// the neighboring suggestion.
    private static func isWordUnit(_ unit: UInt16?) -> Bool {
        guard let unit else { return false }
        guard let scalar = Unicode.Scalar(unit) else { return true }
        return CharacterSet.alphanumerics.contains(scalar)
    }
}

struct TextChunk: Equatable {
    let text: String
    /// UTF-16 offset of the chunk within the full text.
    let offset: Int
}

/// Splits text into groups of whole sentences that never cross a line break,
/// so an edit re-checks only the chunk it touched.
enum TextChunker {
    static let targetLength = 400

    static func chunks(of text: String) -> [TextChunk] {
        let nsText = text as NSString
        var ranges: [NSRange] = []
        nsText.enumerateSubstrings(
            in: NSRange(location: 0, length: nsText.length),
            options: .byParagraphs
        ) { _, paragraphRange, _, _ in
            var pending: NSRange?
            nsText.enumerateSubstrings(in: paragraphRange, options: .bySentences) { _, sentenceRange, _, _ in
                if let current = pending, current.length + sentenceRange.length > targetLength {
                    ranges.append(current)
                    pending = sentenceRange
                } else {
                    pending = pending.map { NSUnionRange($0, sentenceRange) } ?? sentenceRange
                }
            }
            if let pending { ranges.append(pending) }
        }
        return ranges.compactMap { range in
            let chunk = nsText.substring(with: range)
            let leading = chunk.utf16.prefix { unit in
                guard let scalar = Unicode.Scalar(unit) else { return false }
                return CharacterSet.whitespacesAndNewlines.contains(scalar)
            }.count
            let trimmed = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.utf16.count >= 3 else { return nil }
            return TextChunk(text: trimmed, offset: range.location + leading)
        }
    }
}

@MainActor
final class SuggestionEngine {
    private static let cacheLimit = 512
    /// Longest field, in UTF-16 units, that is checked at all.
    static let maxTextLength = 8_000

    private let spellChecker: SpellingChecking
    private let correctionChecker: CorrectionChecking
    private let styleChecker: StyleChecking
    /// Accepted suggestions keyed by chunk text, with chunk-relative offsets.
    private var cache: [String: [WritingSuggestion]] = [:]
    private var cacheOrder: [String] = []

    init(
        modelManager: ModelManager,
        spellChecker: SpellingChecking = NativeSpellChecker(),
        correctionChecker: CorrectionChecking? = nil,
        styleChecker: StyleChecking? = nil
    ) {
        self.spellChecker = spellChecker
        self.correctionChecker = correctionChecker
            ?? LlamaCorrectionChecker(modelManager: modelManager)
        self.styleChecker = styleChecker
            ?? LlamaStyleChecker(modelManager: modelManager)
    }

    /// Native spelling does not depend on the downloaded model and can be
    /// displayed while Gemma is still downloading or loading.
    func spellingSuggestions(
        for text: String,
        caret: Int? = nil
    ) -> [WritingSuggestion] {
        guard text.count >= 3, text.utf16.count <= Self.maxTextLength else {
            return []
        }
        return TextChunker.chunks(of: text).flatMap { chunk in
            let relativeCaret = caret.map { $0 - chunk.offset }
            return SuggestionPolicy.accepted(
                spellChecker.suggestions(
                    in: chunk.text,
                    caret: relativeCaret
                ),
                in: chunk.text
            ).map { $0.shifted(by: chunk.offset) }
        }
    }

    /// Checks each chunk, reusing cached results, starting with the chunk
    /// nearest `caret`. `onProgress` receives every suggestion found so far.
    func suggestions(
        for text: String,
        caret: Int? = nil,
        onProgress: ([WritingSuggestion]) -> Void = { _ in }
    ) async throws -> [WritingSuggestion] {
        guard text.count >= 3, text.utf16.count <= Self.maxTextLength else { return [] }
        let chunks = TextChunker.chunks(of: text)
        var found: [Int: [WritingSuggestion]] = [:]
        var pending: [(index: Int, chunk: TextChunk)] = []
        for (index, chunk) in chunks.enumerated() {
            if let cached = cache[chunk.text] {
                found[index] = cached.map { $0.shifted(by: chunk.offset) }
            } else {
                pending.append((index, chunk))
            }
        }
        if let caret {
            pending.sort { distance($0.chunk, caret) < distance($1.chunk, caret) }
        }

        func collected() -> [WritingSuggestion] {
            found.keys.sorted().flatMap { found[$0] ?? [] }
        }
        if !found.isEmpty { onProgress(collected()) }

        for (index, chunk) in pending {
            let relativeCaret = caret.map { $0 - chunk.offset }
            let nativeSpelling = spellChecker.suggestions(
                in: chunk.text,
                caret: relativeCaret
            )
            var corrections = SuggestionPolicy.accepted(
                nativeSpelling,
                in: chunk.text
            )
            var accepted = corrections
            found[index] = accepted.map { $0.shifted(by: chunk.offset) }
            if !accepted.isEmpty { onProgress(collected()) }

            // Grammar and punctuation decode together. Native spelling can be
            // shown before either finishes.
            let modelCorrections = try await correctionChecker.suggestions(
                for: chunk.text
            ) { partial in
                accepted = SuggestionPolicy.accepted(
                    nativeSpelling + partial,
                    in: chunk.text
                )
                found[index] = accepted.map { $0.shifted(by: chunk.offset) }
                onProgress(collected())
            }
            corrections = nativeSpelling + modelCorrections

            // Tone/style is intentionally deferred so correction feedback is
            // never held up by the slower yellow-suggestion pass.
            let style = try await styleChecker.suggestions(for: chunk.text)
            accepted = SuggestionPolicy.accepted(
                corrections + style,
                in: chunk.text
            )
            found[index] = accepted.map { $0.shifted(by: chunk.offset) }
            onProgress(collected())
            store(accepted, for: chunk.text)
        }
        return collected()
    }

    private func distance(_ chunk: TextChunk, _ caret: Int) -> Int {
        let end = chunk.offset + chunk.text.utf16.count
        if caret < chunk.offset { return chunk.offset - caret }
        return caret > end ? caret - end : 0
    }

    private func store(_ suggestions: [WritingSuggestion], for chunk: String) {
        if cache.updateValue(suggestions, forKey: chunk) == nil {
            cacheOrder.append(chunk)
        }
        if cacheOrder.count > Self.cacheLimit {
            cache.removeValue(forKey: cacheOrder.removeFirst())
        }
    }
}
