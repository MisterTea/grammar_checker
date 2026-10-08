import Foundation

enum SuggestionCategory: String, Codable, CaseIterable {
    case spelling
    case grammar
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
    static let corrections = """
    You fix spelling and grammar mistakes. Return exactly one compact, single-line JSON object and no prose.
    Only fix words that are misspelled or sentences that are ungrammatical in standard English. If the text is already correct, return {"edits":[]}. Most text is already correct.
    Never rewrite correct wording, change tense or number that is already correct, or improve style.

    Examples:
    Text: She go to the libary every day.
    {"edits":[{"source":"She go","category":"grammar","rationale":"Subject-verb agreement.","replacement":"She goes","start":0,"length":6,"confidence":0.95},{"source":"libary","category":"spelling","rationale":"Misspelling.","replacement":"library","start":13,"length":6,"confidence":0.99}]}
    Text: The number of people who work from home is growing.
    {"edits":[]}
    Text: These problems are among the crucial issues that companies face.
    {"edits":[]}
    Text: He has went home already.
    {"edits":[{"source":"has went","category":"grammar","rationale":"Past participle required after has.","replacement":"has gone","start":3,"length":8,"confidence":0.95}]}

    Categories are spelling and grammar. `source` is an exact, unique, contiguous substring of the input; `start` and `length` are its UTF-16 offset and length. Name the broken rule in `rationale` before the `replacement`.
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
    - Correct spelling or grammar alone; another checker handles those.
    - Change names, facts, technical terms, or the request itself.

    Rules:
    - "source" is an exact, unique, contiguous substring of the input; use the smallest phrase that carries the tone problem.
    - "start" and "length" are its UTF-16 offset and length.
    - Use category "style". Confidence is your certainty that a careful editor would change the tone.
    - The rationale must mention tone.
    """

    static let splices = """
    You find comma splices. A comma splice is a comma that joins two independent clauses (each has its own subject and verb and could stand alone as a sentence, or the second is a command such as "please call me") with no coordinating conjunction (and, but, or, so, yet, for, nor) after the comma.
    Not comma splices: commas after introductory words or clauses ("However,", "When you arrive,", "Sorry,", "Yes,"), commas before a name ("Thanks, Maria"), commas in lists, commas around descriptive clauses ("Zijun, who has the exams, is here"), and commas followed by a conjunction.
    For each comma in the text, decide whether it is a comma splice. Return one compact JSON object: {"splices":["<the word before the comma>, <the word after it>", ...]}. Return {"splices":[]} when there are none.
    """

    static func user(text: String) -> String {
        return """
        Analyze this text:
        \(text)
        """
    }
}

/// One model call per chunk and pass. Each pass contributes only its own
/// categories: rule-first corrections for spelling and grammar, a narrow
/// comma-splice check the corrections prompt misses, and a separate tone
/// prompt for style.
enum SuggestionPass: CaseIterable {
    case corrections
    case splices
    case style

    var system: String {
        switch self {
        case .corrections: return SuggestionPrompt.corrections
        case .splices: return SuggestionPrompt.splices
        case .style: return SuggestionPrompt.style
        }
    }

    func admits(_ category: SuggestionCategory) -> Bool {
        switch self {
        case .corrections: return category.isCorrection
        case .splices: return category == .grammar
        case .style: return !category.isCorrection
        }
    }

    func suggestions(from output: String, in text: String) throws -> [WritingSuggestion] {
        switch self {
        case .splices: return CommaSpliceParser.edits(from: output, in: text)
        case .corrections, .style: return try SuggestionParser.parse(output).filter { admits($0.category) }
        }
    }
}

/// Turns the splice pass's `{"splices":["before, after", ...]}` into edits
/// that replace the comma with a period. The model over-reports, so a splice
/// is kept only when the word after the comma opens a new clause, and the
/// text before it is a clause of at least three words that doesn't open
/// like an introduction ("When you arrive, call me", "In my opinion, it").
enum CommaSpliceParser {
    static let clauseStarts: Set<String> = [
        "i", "we", "you", "he", "she", "it", "they", "please", "let", "there", "this", "that"
    ]
    static let introductions: Set<String> = [
        "when", "if", "although", "though", "because", "after", "before", "since", "while",
        "unless", "as", "once", "until", "whenever", "whether", "even",
        "in", "on", "at", "for", "of", "by", "with", "from", "during", "to", "according",
        "besides", "despite", "without", "through", "like", "unlike", "first", "second", "finally"
    ]
    static let rationale = "Comma splice joins two complete sentences."

    private struct Envelope: Decodable { let splices: [String] }

    static func edits(from output: String, in text: String) -> [WritingSuggestion] {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(output.utf8)) else { return [] }
        let nsText = text as NSString
        var edits: [Int: WritingSuggestion] = [:]
        for pair in envelope.splices {
            guard let comma = pair.firstIndex(of: ","),
                  let before = pair[..<comma].split(whereSeparator: \.isWhitespace).last.map(trimmed),
                  let after = pair[pair.index(after: comma)...].split(whereSeparator: \.isWhitespace).first.map(trimmed),
                  !before.isEmpty, clauseStarts.contains(after.lowercased()),
                  let pattern = try? NSRegularExpression(pattern:
                    "\\b\(NSRegularExpression.escapedPattern(for: before)),(\\s+)\(NSRegularExpression.escapedPattern(for: after))\\b")
            else { continue }
            for match in pattern.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
                let commaLocation = match.range.location + (before as NSString).length
                let span = NSRange(location: commaLocation, length: NSMaxRange(match.range) - commaLocation)
                guard edits[commaLocation] == nil, isSplice(at: commaLocation, in: nsText) else { continue }
                let spacing = nsText.substring(with: match.range(at: 1))
                edits[commaLocation] = WritingSuggestion(
                    start: span.location,
                    length: span.length,
                    source: nsText.substring(with: span),
                    replacement: "." + spacing + after.prefix(1).uppercased() + after.dropFirst(),
                    category: .grammar,
                    confidence: 0.95,
                    rationale: rationale
                )
            }
        }
        return edits.keys.sorted().compactMap { edits[$0] }
    }

    private static func isSplice(at comma: Int, in text: NSString) -> Bool {
        let head = text.substring(to: comma)
        let sentence = head.components(separatedBy: CharacterSet(charactersIn: ".!?\n")).last ?? head
        let clause = sentence.components(separatedBy: CharacterSet(charactersIn: ",;:")).last ?? sentence
        let words = clause.split(whereSeparator: \.isWhitespace).map(trimmed)
        guard words.count >= 3, let first = words.first else { return false }
        return !introductions.contains(first.lowercased())
    }

    private static func trimmed(_ word: Substring) -> String {
        word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”‘’()"))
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
        case .grammar: return 0.95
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

    private let modelManager: ModelManager
    /// Accepted suggestions keyed by chunk text, with chunk-relative offsets.
    private var cache: [String: [WritingSuggestion]] = [:]
    private var cacheOrder: [String] = []

    init(modelManager: ModelManager) {
        self.modelManager = modelManager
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
            // Passes run in order so corrections appear before the style
            // pass finishes; running them concurrently is no faster.
            var proposed: [WritingSuggestion] = []
            var accepted: [WritingSuggestion] = []
            for pass in SuggestionPass.allCases {
                try Task.checkCancellation()
                let output = try await modelManager.generate(
                    system: pass.system,
                    prompt: SuggestionPrompt.user(text: chunk.text)
                )
                try Task.checkCancellation()
                proposed += try pass.suggestions(from: output, in: chunk.text)
                accepted = SuggestionPolicy.accepted(proposed, in: chunk.text)
                found[index] = accepted.map { $0.shifted(by: chunk.offset) }
                onProgress(collected())
            }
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
