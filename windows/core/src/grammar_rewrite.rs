//! The grammar pass. The model rewrites the text with clear errors fixed and
//! is then asked, in the same conversation, whether the rewrite is actually
//! better; its changes are kept only if "Yes" has a probability of at least
//! `CUTOFF`. Word-level differences become edits. Differences that only touch
//! punctuation or capitalization, and single misspelled words, are left to the
//! punctuation pass and the spelling checker. Mirrors
//! `batch_checker/grammar_rewrite.py` and the macOS `GrammarRewrite.swift`.

use std::sync::OnceLock;

use regex::Regex;

use crate::engine::{Error, Model};
use crate::prompts::{GRAMMAR_CHECK, GRAMMAR_REWRITE};
use crate::suggestion::{Category, Suggestion};
use crate::text::utf16_len;

pub const CUTOFF: f64 = 0.7;
/// A rewrite less similar than this is a refusal or a hallucination.
pub const MINIMUM_SIMILARITY: f64 = 0.6;

pub fn user(text: &str) -> String {
    format!("Text: {text}")
}

pub fn suggestions(text: &str, model: &dyn Model, misspelled: &dyn Fn(&str) -> bool) -> Result<Vec<Suggestion>, Error> {
    let prompt = user(text);
    let rewrite = cleaned(&model.generate(GRAMMAR_REWRITE, &prompt)?);
    let found = edits(text, &rewrite, misspelled);
    if found.is_empty() {
        return Ok(found);
    }
    let approval = model.yes_probability(GRAMMAR_REWRITE, &prompt, &rewrite, GRAMMAR_CHECK)?;
    Ok(if approval >= CUTOFF { found } else { Vec::new() })
}

/// The rewrite's first line, without an echoed "Text:" or "Corrected:".
pub fn cleaned(output: &str) -> String {
    static LABEL: OnceLock<Regex> = OnceLock::new();
    let line = output.trim().lines().next().unwrap_or("");
    let label = LABEL.get_or_init(|| Regex::new(r"^(Text|Corrected):\s*").unwrap());
    label.replace(line, "").trim().to_owned()
}

pub fn similarity(a: &str, b: &str) -> f64 {
    let a: Vec<char> = a.chars().collect();
    let b: Vec<char> = b.chars().collect();
    if a.is_empty() && b.is_empty() {
        return 1.0;
    }
    let mut previous = vec![0usize; b.len() + 1];
    for x in &a {
        let mut current = vec![0usize];
        for (j, y) in b.iter().enumerate() {
            current.push(if x == y { previous[j] + 1 } else { previous[j + 1].max(current[j]) });
        }
        previous = current;
    }
    2.0 * previous[b.len()] as f64 / (a.len() + b.len()) as f64
}

pub fn edits(text: &str, rewrite: &str, misspelled: &dyn Fn(&str) -> bool) -> Vec<Suggestion> {
    if rewrite.is_empty() || similarity(text, rewrite) < MINIMUM_SIMILARITY {
        return Vec::new();
    }
    let source_spans = words(text);
    let target_spans = words(rewrite);
    let source: Vec<&str> = source_spans.iter().map(|&(a, b)| &text[a..b]).collect();
    let target: Vec<&str> = target_spans.iter().map(|&(a, b)| &rewrite[a..b]).collect();
    let mut result = Vec::new();
    for (mut s, mut s_end, mut t, mut t_end) in hunks(&source, &target) {
        // An insertion replaces the word before it (or after, at the start).
        if s == s_end {
            if s > 0 && t > 0 {
                s -= 1;
                t -= 1;
            } else if s_end < source.len() && t_end < target.len() {
                s_end += 1;
                t_end += 1;
            } else {
                continue;
            }
        }
        let mut start = source_spans[s].0;
        let end = source_spans[s_end - 1].1;
        let replacement = if t < t_end { &rewrite[target_spans[t].0..target_spans[t_end - 1].1] } else { "" };
        if letters(&text[start..end]) == letters(replacement) {
            continue;
        }
        if s_end - s == 1 && t_end - t == 1 && misspelled(&text[start..end]) {
            continue;
        }
        if replacement.is_empty() && s > 0 {
            // A deletion also removes the space before the word.
            start = source_spans[s - 1].1;
        }
        result.push(Suggestion::new(
            utf16_len(&text[..start]),
            &text[start..end],
            replacement,
            Category::Grammar,
            0.95,
            "Grammar correction.",
        ));
    }
    result
}

/// Maximal unequal runs between `source` and `target` along one longest
/// common subsequence: (source start, end, target start, end).
pub fn hunks(source: &[&str], target: &[&str]) -> Vec<(usize, usize, usize, usize)> {
    let (n, m) = (source.len(), target.len());
    let mut table = vec![vec![0usize; m + 1]; n + 1];
    for i in (0..n).rev() {
        for j in (0..m).rev() {
            table[i][j] = if source[i] == target[j] {
                table[i + 1][j + 1] + 1
            } else {
                table[i + 1][j].max(table[i][j + 1])
            };
        }
    }
    let mut result = Vec::new();
    let (mut i, mut j) = (0, 0);
    let mut start: Option<(usize, usize)> = None;
    while i < n || j < m {
        if i < n && j < m && source[i] == target[j] {
            if let Some((s, t)) = start.take() {
                result.push((s, i, t, j));
            }
            i += 1;
            j += 1;
            continue;
        }
        start.get_or_insert((i, j));
        if j < m && (i == n || table[i][j + 1] >= table[i + 1][j]) {
            j += 1;
        } else {
            i += 1;
        }
    }
    if let Some((s, t)) = start {
        result.push((s, n, t, m));
    }
    result
}

/// Strips the punctuation a word may carry before a dictionary lookup.
pub fn bare_word(word: &str) -> &str {
    word.trim_matches(|c| ".,;:!?\"'()[]{}".contains(c))
}

fn words(text: &str) -> Vec<(usize, usize)> {
    static WORD: OnceLock<Regex> = OnceLock::new();
    let word = WORD.get_or_init(|| Regex::new(r"\S+").unwrap());
    word.find_iter(text).map(|m| (m.start(), m.end())).collect()
}

fn letters(text: &str) -> String {
    text.to_lowercase().chars().filter(|c| c.is_alphanumeric()).collect()
}

/// The same cases as `batch_checker/test_grammar_rewrite.py` and the macOS
/// `GrammarRewriteTests.swift`.
#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    fn edits_of(text: &str, rewrite: &str, misspelled: &[&str]) -> Vec<(String, String, i64, i64)> {
        edits(text, rewrite, &|word| misspelled.contains(&word))
            .into_iter()
            .map(|e| (e.source, e.replacement, e.start, e.length))
            .collect()
    }

    fn one(source: &str, replacement: &str, start: i64, length: i64) -> Vec<(String, String, i64, i64)> {
        vec![(source.into(), replacement.into(), start, length)]
    }

    #[test]
    fn a_changed_word_becomes_an_edit() {
        assert_eq!(edits_of("She go to the store yesterday.", "She went to the store yesterday.", &[]), one("go", "went", 4, 2));
    }

    #[test]
    fn an_insertion_replaces_the_preceding_word() {
        assert_eq!(edits_of("I went store.", "I went to the store.", &[]), one("went", "went to the", 2, 4));
        assert_eq!(edits_of("Dog barked.", "The dog barked.", &[]), one("Dog", "The dog", 0, 3));
    }

    #[test]
    fn a_deletion_removes_the_space_before_it() {
        assert_eq!(edits_of("He has has gone.", "He has gone.", &[]), one(" has", "", 6, 4));
    }

    #[test]
    fn offsets_are_utf16() {
        assert_eq!(edits_of("🙂 She go home.", "🙂 She goes home.", &[]), one("go", "goes", 7, 2));
    }

    #[test]
    fn punctuation_capitalization_and_spelling_are_left_to_the_other_passes() {
        assert!(edits_of("Hi I wanted to say thanks.", "Hi, I wanted to say thanks.", &[]).is_empty());
        assert!(edits_of("See you on monday.", "See you on Monday.", &[]).is_empty());
        assert!(edits_of("The team recieved the notes.", "The team received the notes.", &["recieved"]).is_empty());
        assert_eq!(
            edits_of("The team recieve the notes.", "The team received the notes.", &[]),
            one("recieve", "received", 9, 7)
        );
    }

    #[test]
    fn a_dissimilar_rewrite_is_ignored() {
        assert!(edits_of("She go to the store.", "Sorry, I can't help with that.", &[]).is_empty());
        assert!(edits_of("She go to the store.", "", &[]).is_empty());
    }

    #[test]
    fn cleaned_keeps_the_first_line_without_an_echoed_label() {
        assert_eq!(cleaned("Corrected: She goes.\nMore text"), "She goes.");
        assert_eq!(cleaned("  Text: She goes.  "), "She goes.");
    }

    struct Fake {
        rewrite: String,
        approval: f64,
        asked: Mutex<Vec<String>>,
    }

    impl Model for Fake {
        fn generate(&self, system: &str, prompt: &str) -> Result<String, Error> {
            assert_eq!(system, GRAMMAR_REWRITE);
            assert!(prompt.starts_with("Text: "));
            Ok(self.rewrite.clone())
        }
        fn yes_probability(&self, _: &str, _: &str, answer: &str, question: &str) -> Result<f64, Error> {
            assert_eq!(question, GRAMMAR_CHECK);
            self.asked.lock().unwrap().push(answer.into());
            Ok(self.approval)
        }
    }

    #[test]
    fn the_follow_up_gates_the_edits_at_the_cutoff() {
        let run = |text: &str, rewrite: &str, approval: f64| {
            let model = Fake { rewrite: rewrite.into(), approval, asked: Mutex::new(Vec::new()) };
            let found = suggestions(text, &model, &|_| false).unwrap();
            (found.into_iter().map(|s| s.replacement).collect::<Vec<_>>(), model.asked.into_inner().unwrap().len())
        };
        assert_eq!(run("She go home.", "She goes home.", CUTOFF), (vec!["goes".to_owned()], 1));
        assert_eq!(run("She go home.", "She goes home.", 0.69), (vec![], 1));
        assert_eq!(run("She goes home.", "She goes home.", 1.0), (vec![], 0), "No follow-up without edits");
    }
}
