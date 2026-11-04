import AppKit
import Foundation

/// The grammar pass. The model rewrites the text with clear errors fixed and
/// is then asked, in the same conversation, whether the rewrite is actually
/// better; its changes are kept only if "Yes" has a probability of at least
/// `cutoff`. Word-level differences become edits. Differences that only touch
/// punctuation or capitalization, and single misspelled words, are left to the
/// punctuation pass and the spelling checker. Mirrors
/// `batch_checker/grammar_rewrite.py`.
enum GrammarRewrite {
    static let cutoff = 0.7
    /// A rewrite less similar than this is a refusal or a hallucination.
    static let minimumSimilarity = 0.6

    static func user(_ text: String) -> String {
        "Text: \(text)"
    }

    /// `generate` returns the rewrite of its prompt; `approve` asks the
    /// follow-up after the rewrite and returns the probability of "Yes".
    @MainActor
    static func suggestions(
        for text: String,
        generate: (_ system: String, _ prompt: String) async throws -> String,
        approve: (_ system: String, _ prompt: String, _ rewrite: String) async throws -> Double,
        misspelled: (String) -> Bool = nativeMisspelled
    ) async throws -> [WritingSuggestion] {
        let system = SuggestionPass.grammar.system
        let prompt = SuggestionPass.grammar.prompt(for: text)
        let rewrite = cleaned(try await generate(system, prompt))
        let found = edits(in: text, rewrite: rewrite, misspelled: misspelled)
        guard !found.isEmpty else { return [] }
        return try await approve(system, prompt, rewrite) >= cutoff ? found : []
    }

    /// The rewrite's first line, without an echoed "Text:" or "Corrected:".
    static func cleaned(_ output: String) -> String {
        let line = output.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines).first ?? ""
        return line.replacingOccurrences(of: #"^(Text|Corrected):\s*"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    static func similarity(_ a: String, _ b: String) -> Double {
        let a = Array(a.unicodeScalars), b = Array(b.unicodeScalars)
        guard !a.isEmpty || !b.isEmpty else { return 1 }
        var previous = Array(repeating: 0, count: b.count + 1)
        for x in a {
            var current = [0]
            for (j, y) in b.enumerated() {
                current.append(x == y ? previous[j] + 1 : max(previous[j + 1], current[j]))
            }
            previous = current
        }
        return 2 * Double(previous[b.count]) / Double(a.count + b.count)
    }

    static func edits(in text: String, rewrite: String, misspelled: (String) -> Bool) -> [WritingSuggestion] {
        guard !rewrite.isEmpty, similarity(text, rewrite) >= minimumSimilarity else { return [] }
        let nsText = text as NSString
        let nsRewrite = rewrite as NSString
        let sourceSpans = words(in: text)
        let targetSpans = words(in: rewrite)
        let source = sourceSpans.map(nsText.substring(with:))
        let target = targetSpans.map(nsRewrite.substring(with:))
        var result: [WritingSuggestion] = []
        for hunk in hunks(source, target) {
            var (s, sEnd, t, tEnd) = (hunk.source.lowerBound, hunk.source.upperBound, hunk.target.lowerBound, hunk.target.upperBound)
            // An insertion replaces the word before it (or after, at the start).
            if s == sEnd {
                if s > 0 && t > 0 {
                    s -= 1
                    t -= 1
                } else if sEnd < source.count && tEnd < target.count {
                    sEnd += 1
                    tEnd += 1
                } else {
                    continue
                }
            }
            var start = sourceSpans[s].location
            let end = NSMaxRange(sourceSpans[sEnd - 1])
            let replacement = t < tEnd
                ? nsRewrite.substring(with: NSRange(location: targetSpans[t].location,
                                                    length: NSMaxRange(targetSpans[tEnd - 1]) - targetSpans[t].location))
                : ""
            var original = nsText.substring(with: NSRange(location: start, length: end - start))
            if letters(original) == letters(replacement) { continue }
            if sEnd - s == 1 && tEnd - t == 1 && misspelled(original) { continue }
            if replacement.isEmpty {
                // A deletion also removes the space before the word.
                if s > 0 { start = NSMaxRange(sourceSpans[s - 1]) }
                original = nsText.substring(with: NSRange(location: start, length: end - start))
            }
            result.append(WritingSuggestion(
                start: start,
                length: end - start,
                source: original,
                replacement: replacement,
                category: .grammar,
                confidence: 0.95,
                rationale: "Grammar correction."
            ))
        }
        return result
    }

    /// Maximal unequal runs between `source` and `target` along one longest
    /// common subsequence.
    static func hunks(_ source: [String], _ target: [String]) -> [(source: Range<Int>, target: Range<Int>)] {
        let n = source.count, m = target.count
        var table = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i][j] = source[i] == target[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var result: [(source: Range<Int>, target: Range<Int>)] = []
        var i = 0, j = 0
        var start: (Int, Int)?
        while i < n || j < m {
            if i < n, j < m, source[i] == target[j] {
                if let (s, t) = start {
                    result.append((s..<i, t..<j))
                    start = nil
                }
                i += 1
                j += 1
                continue
            }
            if start == nil { start = (i, j) }
            if j < m && (i == n || table[i][j + 1] >= table[i + 1][j]) {
                j += 1
            } else {
                i += 1
            }
        }
        if let (s, t) = start { result.append((s..<n, t..<m)) }
        return result
    }

    static func nativeMisspelled(_ word: String) -> Bool {
        let stripped = word.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"'()[]{}"))
        guard !stripped.isEmpty else { return false }
        return NSSpellChecker.shared.checkSpelling(of: stripped, startingAt: 0).location != NSNotFound
    }

    private static func words(in text: String) -> [NSRange] {
        let pattern = try! NSRegularExpression(pattern: #"\S+"#)
        return pattern.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range)
    }

    private static func letters(_ text: String) -> String {
        String(String.UnicodeScalarView(text.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains)))
    }
}
