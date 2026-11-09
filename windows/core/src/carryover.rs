//! Keeps suggestions on screen across edits that don't touch them.

use std::collections::BTreeSet;

use crate::suggestion::Suggestion;
use crate::text::slice;

/// Moves `suggestions` from `old` to `new`. Suggestions the edit touched,
/// including words it extended, are dropped; later ones are shifted.
pub fn carry(suggestions: &[Suggestion], old: &str, new: &str) -> Vec<Suggestion> {
    if old == new {
        return suggestions.to_vec();
    }
    let old_units: Vec<u16> = old.encode_utf16().collect();
    let new_units: Vec<u16> = new.encode_utf16().collect();
    let shorter = old_units.len().min(new_units.len());
    let mut prefix = 0;
    while prefix < shorter && old_units[prefix] == new_units[prefix] {
        prefix += 1;
    }
    let mut suffix = 0;
    while suffix < shorter - prefix
        && old_units[old_units.len() - 1 - suffix] == new_units[new_units.len() - 1 - suffix]
    {
        suffix += 1;
    }
    let old_edit_end = old_units.len() - suffix;
    let removed = &old_units[prefix..old_edit_end];
    let inserted = &new_units[prefix..new_units.len() - suffix];
    let delta = new_units.len() as i64 - old_units.len() as i64;
    let (prefix, old_edit_end) = (prefix as i64, old_edit_end as i64);

    suggestions
        .iter()
        .filter_map(|suggestion| {
            let end = suggestion.end();
            let moved = if end < prefix
                || (end == prefix && !is_word_unit(removed.first()) && !is_word_unit(inserted.first()))
            {
                suggestion.clone()
            } else if suggestion.start > old_edit_end
                || (suggestion.start == old_edit_end
                    && !is_word_unit(removed.last())
                    && !is_word_unit(inserted.last()))
            {
                suggestion.shifted(delta)
            } else {
                return None;
            };
            (slice(new, moved.start as usize, moved.length as usize) == Some(moved.source.as_str())).then_some(moved)
        })
        .collect()
}

/// Adds `fresh` suggestions that don't overlap any `kept` one.
pub fn merge(kept: &[Suggestion], fresh: &[Suggestion]) -> Vec<Suggestion> {
    let span = |s: &Suggestion| s.start..s.start + s.length.max(1);
    let mut occupied: BTreeSet<i64> = kept.iter().flat_map(span).collect();
    let mut merged = kept.to_vec();
    for suggestion in fresh {
        if span(suggestion).any(|unit| occupied.contains(&unit)) {
            continue;
        }
        occupied.extend(span(suggestion));
        merged.push(suggestion.clone());
    }
    merged.sort_by_key(|s| s.start);
    merged
}

/// Surrogate halves count as word characters, so edits next to them drop
/// the neighboring suggestion.
fn is_word_unit(unit: Option<&u16>) -> bool {
    let Some(&unit) = unit else { return false };
    match char::from_u32(unit as u32) {
        Some(character) => character.is_alphanumeric(),
        None => true,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::suggestion::Category;
    use crate::text::utf16_len;

    fn edit(source: &str, text: &str, replacement: &str) -> Suggestion {
        let start = utf16_len(&text[..text.find(source).unwrap()]);
        Suggestion::new(start, source, replacement, Category::Spelling, 0.99, "Misspelling")
    }

    #[test]
    fn accepting_one_fix_keeps_and_shifts_the_others() {
        let (old, new) = ("Teh cat go to teh store.", "Teh cat goes to teh store.");
        let carried = carry(&[edit("Teh", old, "x"), edit("go", old, "x"), edit("teh", old, "x")], old, new);
        assert_eq!(carried, [edit("Teh", new, "x"), edit("teh", new, "x")]);
    }

    #[test]
    fn drops_suggestions_the_edit_touched_or_extended() {
        let old = "She go home now.";
        let (go, home) = (edit("go", old, "x"), edit("home", old, "x"));
        let both = [go.clone(), home.clone()];
        assert_eq!(carry(&both, old, "She goes home now."), [home.shifted(2)]);
        assert_eq!(carry(&both, old, "She go homes now."), std::slice::from_ref(&go));
        assert_eq!(carry(&both, old, "She go, home now."), [go, home.shifted(1)]);
    }

    #[test]
    fn merge_adds_only_non_overlapping_fresh_suggestions() {
        let text = "She go to teh store.";
        let kept = edit("go", text, "goes");
        let fresh = edit("teh", text, "the");
        assert_eq!(merge(std::slice::from_ref(&kept), &[edit("She go", text, "She goes"), fresh.clone()]), [kept, fresh]);
    }
}
