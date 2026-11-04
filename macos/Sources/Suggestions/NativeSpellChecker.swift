import AppKit
import Foundation

protocol SpellingChecking {
    func suggestions(in text: String, caret: Int?) -> [WritingSuggestion]
}

/// Uses the user's macOS dictionaries, learned words, ignored words, and
/// preferred languages. It intentionally leaves grammar and punctuation to
/// the other providers.
final class NativeSpellChecker: SpellingChecking {
    private let checker: NSSpellChecker
    private let documentTag: Int

    init(checker: NSSpellChecker = .shared, documentTag: Int? = nil) {
        self.checker = checker
        self.documentTag = documentTag ?? NSSpellChecker.uniqueSpellDocumentTag()
        checker.automaticallyIdentifiesLanguages = true
    }

    deinit {
        checker.closeSpellDocument(withTag: documentTag)
    }

    func suggestions(in text: String, caret: Int?) -> [WritingSuggestion] {
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        guard fullRange.length > 0 else { return [] }

        let results = checker.check(
            text,
            range: fullRange,
            types: NSTextCheckingResult.CheckingType.spelling.rawValue,
            options: [:],
            inSpellDocumentWithTag: documentTag,
            orthography: nil,
            wordCount: nil
        )
        return results.compactMap { result in
            let range = result.range
            guard range.location != NSNotFound,
                  range.length > 0,
                  NSMaxRange(range) <= nsText.length,
                  !isIncompleteWord(range, in: text, caret: caret)
            else { return nil }

            let language = checker.language(
                forWordRange: range,
                in: text,
                orthography: nil
            )
            guard let replacement = checker.guesses(
                forWordRange: range,
                in: text,
                language: language,
                inSpellDocumentWithTag: documentTag
            )?.first else { return nil }
            let source = nsText.substring(with: range)
            guard replacement.caseInsensitiveCompare(source) != .orderedSame else {
                return nil
            }
            return WritingSuggestion(
                start: range.location,
                length: range.length,
                source: source,
                replacement: replacement,
                category: .spelling,
                confidence: 1,
                rationale: "Misspelling found by the macOS dictionary."
            )
        }
    }

    private func isIncompleteWord(
        _ range: NSRange,
        in text: String,
        caret: Int?
    ) -> Bool {
        guard let caret, caret >= range.location, caret <= NSMaxRange(range) else {
            return false
        }
        // A caret within a token, or directly after a token at the end of the
        // current text, means the user may still be typing it.
        if caret < NSMaxRange(range) { return true }
        let nsText = text as NSString
        guard caret < nsText.length else { return true }
        guard let scalar = Unicode.Scalar(nsText.character(at: caret)) else {
            return true
        }
        return CharacterSet.alphanumerics.contains(scalar)
    }
}

