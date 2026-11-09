use std::collections::BTreeSet;

use crate::suggestion::{Category, Suggestion};
use crate::text::{slice, utf16_len};

/// Valid, confident, non-overlapping suggestions, corrections first.
pub fn accepted(suggestions: &[Suggestion], text: &str) -> Vec<Suggestion> {
    let total = utf16_len(text) as i64;
    let mut ordered: Vec<&Suggestion> = suggestions.iter().collect();
    ordered.sort_by_key(|s| (!s.category.is_correction(), s.start));
    let mut occupied = BTreeSet::new();
    let mut accepted = Vec::new();
    for raw in ordered {
        let Some(suggestion) = rebased(raw, text) else { continue };
        if suggestion.start < 0
            || suggestion.length < 0
            || suggestion.end() > total
            || suggestion.source.is_empty()
            || suggestion.source == suggestion.replacement
            || suggestion.confidence < threshold(suggestion.category)
        {
            continue;
        }
        if slice(text, suggestion.start as usize, suggestion.length as usize) != Some(suggestion.source.as_str()) {
            continue;
        }
        let span = suggestion.start..suggestion.start + suggestion.length.max(1);
        if span.clone().any(|unit| occupied.contains(&unit)) {
            continue;
        }
        if suggestion.category == Category::Style && !is_material_style_edit(&suggestion, total) {
            continue;
        }
        occupied.extend(span);
        accepted.push(suggestion);
    }
    accepted.sort_by_key(|s| s.start);
    accepted
}

/// Moves a suggestion whose offsets are missing or wrong onto its source
/// text, if that text occurs exactly once nearby.
fn rebased(suggestion: &Suggestion, text: &str) -> Option<Suggestion> {
    let total = utf16_len(text) as i64;
    if suggestion.start >= 0
        && suggestion.length >= 0
        && suggestion.end() <= total
        && slice(text, suggestion.start as usize, suggestion.length as usize) == Some(suggestion.source.as_str())
    {
        return Some(suggestion.clone());
    }
    if suggestion.source.is_empty() {
        return None;
    }
    let found = text.find(&suggestion.source)?;
    if text[found + suggestion.source.len()..].contains(&suggestion.source) {
        return None;
    }
    let start = utf16_len(&text[..found]) as i64;
    if suggestion.start >= 0 && (start - suggestion.start).abs() > 64 {
        return None;
    }
    Some(Suggestion { start, length: utf16_len(&suggestion.source) as i64, ..suggestion.clone() })
}

fn threshold(category: Category) -> f64 {
    match category {
        Category::Spelling => 0.98,
        Category::Grammar | Category::Punctuation => 0.95,
        Category::Style => 0.90,
    }
}

fn is_material_style_edit(edit: &Suggestion, total_length: i64) -> bool {
    if edit.length > 120.max(total_length / 3) {
        return false;
    }
    let rationale = edit.rationale.to_lowercase();
    let material_reasons = [
        "clar", "concise", "concision", "ambigu", "redundan",
        "wordy", "wordi", "tone", "repetition", "specific", "direct",
        "coher", "structure",
    ];
    if !material_reasons.iter().any(|reason| rationale.contains(reason)) {
        return false;
    }
    let source_words = edit.source.split_whitespace().count();
    let replacement_words = edit.replacement.split_whitespace().count();
    let source_characters = edit.source.chars().count();
    let removed = source_characters.saturating_sub(edit.replacement.chars().count());
    source_words != replacement_words || removed >= 5 || source_characters >= 24
}

#[cfg(test)]
mod tests {
    use super::*;

    fn edit(start: i64, source: &str, replacement: &str, category: Category, confidence: f64, rationale: &str) -> Suggestion {
        Suggestion {
            start,
            length: utf16_len(source) as i64,
            source: source.into(),
            replacement: replacement.into(),
            category,
            confidence,
            rationale: rationale.into(),
        }
    }

    #[test]
    fn validates_utf16_offsets_and_source() {
        let text = "🙂 She go home.";
        let valid = edit(3, "She go", "She goes", Category::Grammar, 0.95, "Agreement");
        let wrong = edit(2, "She go", "She goes", Category::Grammar, 0.95, "Agreement");
        assert_eq!(accepted(&[valid.clone(), wrong], text), [valid]);
    }

    #[test]
    fn rejects_low_confidence_and_overlapping_edits() {
        let text = "I has apples.";
        let keep = edit(2, "has", "have", Category::Grammar, 0.98, "Agreement");
        let overlap = edit(2, "has", "own", Category::Style, 0.99, "More direct and concise");
        let low = edit(6, "apples", "fruit", Category::Style, 0.7, "Clearer");
        assert_eq!(accepted(&[keep.clone(), overlap, low], text), [keep]);
    }

    #[test]
    fn style_gate_rejects_synonyms_and_allows_concision() {
        let synonym = edit(4, "quick", "rapid", Category::Style, 0.99, "An alternative word");
        assert!(accepted(&[synonym], "The quick fox jumped over the fence.").is_empty());
        let concise = edit(0, "Due to the fact that", "Because", Category::Style, 0.96, "Removes wordiness for concision");
        assert_eq!(accepted(std::slice::from_ref(&concise), "Due to the fact that it rained, we stayed home."), [concise]);
    }

    #[test]
    fn locates_offsetless_edits_by_unique_source() {
        let mut found = edit(-1, "She go", "She goes", Category::Grammar, 0.95, "Agreement");
        found.length = -1;
        let result = accepted(&[found], "🙂 She go home.");
        assert_eq!((result[0].start, result[0].length), (3, 6));
        let mut ambiguous = edit(-1, "the", "a", Category::Grammar, 0.95, "Article");
        ambiguous.length = -1;
        assert!(accepted(&[ambiguous], "the cat saw the dog.").is_empty());
    }
}
