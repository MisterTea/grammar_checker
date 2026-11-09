use std::collections::{HashMap, HashSet, VecDeque};
use std::fmt;
use std::sync::mpsc;
use std::sync::Arc;

use crate::chunker::{self, Chunk};
use crate::grammar_rewrite::{self, bare_word};
use crate::parser;
use crate::policy;
use crate::prompts::{self, PUNCTUATION, STYLE};
use crate::suggestion::{Category, Suggestion};
use crate::text::utf16_len;

#[derive(Debug, Clone, PartialEq)]
pub enum Error {
    Cancelled,
    Failed(String),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Cancelled => write!(f, "cancelled"),
            Error::Failed(message) => write!(f, "{message}"),
        }
    }
}

impl std::error::Error for Error {}

impl Error {
    pub fn failed(message: impl fmt::Display) -> Self {
        Error::Failed(message.to_string())
    }
}

/// A chat model behind llama-server.
pub trait Model: Send + Sync {
    fn generate(&self, system: &str, prompt: &str) -> Result<String, Error>;
    /// Asks `question` after `answer` in the same conversation and returns
    /// the probability of "Yes" against "No".
    fn yes_probability(&self, system: &str, prompt: &str, answer: &str, question: &str) -> Result<f64, Error>;
}

pub trait SpellChecker: Send + Sync {
    /// Misspellings with the dictionary's first guess. The word containing
    /// `caret` is skipped while it may still be incomplete.
    fn suggestions(&self, text: &str, caret: Option<i64>) -> Vec<Suggestion>;
}

/// Longest field, in UTF-16 units, that is checked at all.
pub const MAX_TEXT_LENGTH: usize = 8_000;
const CACHE_LIMIT: usize = 512;

/// Native spelling, which needs no model and can be shown immediately.
pub fn spelling_suggestions(spell: &dyn SpellChecker, text: &str, caret: Option<i64>) -> Vec<Suggestion> {
    if text.chars().count() < 3 || utf16_len(text) > MAX_TEXT_LENGTH {
        return Vec::new();
    }
    chunker::chunks(text)
        .into_iter()
        .flat_map(|chunk| {
            let caret = caret.map(|c| c - chunk.offset as i64);
            policy::accepted(&spell.suggestions(&chunk.text, caret), &chunk.text)
                .into_iter()
                .map(move |s| s.shifted(chunk.offset as i64))
        })
        .collect()
}

pub struct Engine {
    model: Arc<dyn Model>,
    spell: Arc<dyn SpellChecker>,
    /// Accepted suggestions keyed by chunk text, with chunk-relative offsets.
    cache: HashMap<String, Vec<Suggestion>>,
    cache_order: VecDeque<String>,
}

impl Engine {
    pub fn new(model: Arc<dyn Model>, spell: Arc<dyn SpellChecker>) -> Self {
        Engine { model, spell, cache: HashMap::new(), cache_order: VecDeque::new() }
    }

    /// Checks each chunk, reusing cached results, starting with the chunk
    /// nearest `caret`. `on_progress` receives every suggestion found so far.
    pub fn suggestions(
        &mut self,
        text: &str,
        caret: Option<i64>,
        cancelled: &dyn Fn() -> bool,
        on_progress: &mut dyn FnMut(&[Suggestion]),
    ) -> Result<Vec<Suggestion>, Error> {
        if text.chars().count() < 3 || utf16_len(text) > MAX_TEXT_LENGTH {
            return Ok(Vec::new());
        }
        let chunks = chunker::chunks(text);
        let mut found: Vec<Option<Vec<Suggestion>>> = vec![None; chunks.len()];
        let mut pending: Vec<(usize, &Chunk)> = Vec::new();
        for (index, chunk) in chunks.iter().enumerate() {
            match self.cache.get(&chunk.text) {
                Some(cached) => found[index] = Some(shifted(cached, chunk)),
                None => pending.push((index, chunk)),
            }
        }
        if let Some(caret) = caret {
            pending.sort_by_key(|(_, chunk)| distance(chunk, caret));
        }
        let collected = |found: &[Option<Vec<Suggestion>>]| -> Vec<Suggestion> {
            found.iter().flatten().flatten().cloned().collect()
        };
        if found.iter().any(Option::is_some) {
            on_progress(&collected(&found));
        }

        for (index, chunk) in pending {
            if cancelled() {
                return Err(Error::Cancelled);
            }
            let caret = caret.map(|c| c - chunk.offset as i64);
            let native = self.spell.suggestions(&chunk.text, caret);
            let mut accepted = policy::accepted(&native, &chunk.text);
            found[index] = Some(shifted(&accepted, chunk));
            if !accepted.is_empty() {
                on_progress(&collected(&found));
            }

            let mut corrections = native.clone();
            for partial in self.corrections(&chunk.text, &native) {
                corrections.extend(partial?);
                if cancelled() {
                    return Err(Error::Cancelled);
                }
                accepted = policy::accepted(&corrections, &chunk.text);
                found[index] = Some(shifted(&accepted, chunk));
                on_progress(&collected(&found));
            }

            // Tone/style is deferred so correction feedback is never held up
            // by the slower yellow-suggestion pass.
            let style = parsed(&*self.model, STYLE, &chunk.text, Category::Style)?;
            if cancelled() {
                return Err(Error::Cancelled);
            }
            corrections.extend(style);
            accepted = policy::accepted(&corrections, &chunk.text);
            found[index] = Some(shifted(&accepted, chunk));
            on_progress(&collected(&found));
            self.store(&chunk.text, accepted);
        }
        Ok(collected(&found))
    }

    /// Grammar and punctuation decode together; results arrive as each
    /// pass finishes.
    fn corrections(&self, text: &str, native: &[Suggestion]) -> mpsc::IntoIter<Result<Vec<Suggestion>, Error>> {
        let misspelled: HashSet<String> = native.iter().map(|s| s.source.clone()).collect();
        let (sender, receiver) = mpsc::channel();
        let grammar = {
            let (model, text, sender) = (self.model.clone(), text.to_owned(), sender.clone());
            move || {
                let misspelled = |word: &str| misspelled.contains(bare_word(word));
                let _ = sender.send(grammar_rewrite::suggestions(&text, &*model, &misspelled));
            }
        };
        let punctuation = {
            let (model, text) = (self.model.clone(), text.to_owned());
            move || {
                let _ = sender.send(parsed(&*model, PUNCTUATION, &text, Category::Punctuation));
            }
        };
        std::thread::spawn(grammar);
        std::thread::spawn(punctuation);
        receiver.into_iter()
    }

    fn store(&mut self, chunk: &str, suggestions: Vec<Suggestion>) {
        if self.cache.insert(chunk.to_owned(), suggestions).is_none() {
            self.cache_order.push_back(chunk.to_owned());
        }
        if self.cache_order.len() > CACHE_LIMIT {
            if let Some(oldest) = self.cache_order.pop_front() {
                self.cache.remove(&oldest);
            }
        }
    }
}

/// One JSON pass's edits of its own category.
fn parsed(model: &dyn Model, system: &str, text: &str, category: Category) -> Result<Vec<Suggestion>, Error> {
    let output = model.generate(system, &prompts::user(text))?;
    let edits = parser::parse(&output).map_err(|error| Error::failed(format!("unreadable model reply: {error}")))?;
    Ok(edits.into_iter().filter(|edit| edit.category == category).collect())
}

fn shifted(suggestions: &[Suggestion], chunk: &Chunk) -> Vec<Suggestion> {
    suggestions.iter().map(|s| s.shifted(chunk.offset as i64)).collect()
}

fn distance(chunk: &Chunk, caret: i64) -> i64 {
    let start = chunk.offset as i64;
    let end = start + utf16_len(&chunk.text) as i64;
    if caret < start {
        start - caret
    } else if caret > end {
        caret - end
    } else {
        0
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::sync::Mutex;
    use std::time::Duration;

    /// Replies by system prompt; grammar replies are rewrites.
    pub struct FakeModel {
        pub grammar: Box<dyn Fn(&str) -> String + Send + Sync>,
        pub punctuation: String,
        pub style: String,
        pub style_delay: Duration,
        pub prompts: Mutex<Vec<String>>,
    }

    impl Default for FakeModel {
        fn default() -> Self {
            FakeModel {
                grammar: Box::new(|text| text.to_owned()),
                punctuation: r#"{"edits":[]}"#.into(),
                style: r#"{"edits":[]}"#.into(),
                style_delay: Duration::ZERO,
                prompts: Mutex::new(Vec::new()),
            }
        }
    }

    impl Model for FakeModel {
        fn generate(&self, system: &str, prompt: &str) -> Result<String, Error> {
            self.prompts.lock().unwrap().push(prompt.to_owned());
            Ok(match system {
                s if s == crate::prompts::GRAMMAR_REWRITE => (self.grammar)(prompt.trim_start_matches("Text: ")),
                s if s == PUNCTUATION => self.punctuation.clone(),
                _ => {
                    std::thread::sleep(self.style_delay);
                    self.style.clone()
                }
            })
        }
        fn yes_probability(&self, _: &str, _: &str, _: &str, _: &str) -> Result<f64, Error> {
            Ok(1.0)
        }
    }

    pub struct FakeSpell;

    impl SpellChecker for FakeSpell {
        fn suggestions(&self, text: &str, caret: Option<i64>) -> Vec<Suggestion> {
            let Some(found) = text.find("Teh") else { return vec![] };
            let start = utf16_len(&text[..found]);
            if caret == Some(start as i64 + 3) {
                return vec![];
            }
            vec![Suggestion::new(start, "Teh", "The", Category::Spelling, 1.0, "Misspelling")]
        }
    }

    fn engine(model: FakeModel) -> (Engine, Arc<FakeModel>) {
        let model = Arc::new(model);
        (Engine::new(model.clone(), Arc::new(FakeSpell)), model)
    }

    #[test]
    fn reuses_cached_chunks_and_shifts_offsets() {
        let (mut engine, model) = engine(FakeModel::default());
        let first = engine.suggestions("Teh cat sat.", None, &|| false, &mut |_| {}).unwrap();
        assert_eq!(first.iter().map(|s| s.start).collect::<Vec<_>>(), [0]);
        assert_eq!(model.prompts.lock().unwrap().len(), 3);
        let second = engine.suggestions("Hello there.\nTeh cat sat.", None, &|| false, &mut |_| {}).unwrap();
        assert_eq!(model.prompts.lock().unwrap().len(), 6, "only the new line reaches the model");
        assert_eq!(second.iter().map(|s| s.start).collect::<Vec<_>>(), [13]);
    }

    #[test]
    fn each_pass_contributes_only_its_category() {
        let (mut engine, _) = engine(FakeModel {
            grammar: Box::new(|text| text.replace("cat sat", "cat sits")),
            punctuation: r#"{"edits":[{"source":", please","replacement":". Please","category":"punctuation","confidence":0.95,"rationale":"Comma splice."},{"source":"Teh cat","replacement":"A cat","category":"grammar","confidence":0.99}]}"#.into(),
            style: r#"{"edits":[{"source":"sat due to the fact that","replacement":"sat because","category":"style","confidence":0.95,"rationale":"Concision"},{"source":"rained","replacement":"poured","category":"grammar","confidence":0.99}]}"#.into(),
            ..FakeModel::default()
        });
        let found = engine
            .suggestions("Teh cat sat due to the fact that it rained, please wait.", None, &|| false, &mut |_| {})
            .unwrap();
        let summary: Vec<_> = found.iter().map(|s| (s.category, s.source.as_str())).collect();
        assert_eq!(
            summary,
            [(Category::Spelling, "Teh"), (Category::Grammar, "sat"), (Category::Punctuation, ", please")]
        );
    }

    #[test]
    fn corrections_appear_before_the_style_pass_finishes() {
        let (mut engine, _) = engine(FakeModel {
            style: r#"{"edits":[{"source":"due to the fact that","replacement":"because","category":"style","confidence":0.95,"rationale":"Concision"}]}"#.into(),
            style_delay: Duration::from_millis(50),
            ..FakeModel::default()
        });
        let mut snapshots = Vec::new();
        let found = engine
            .suggestions("Teh cat sat due to the fact that it rained.", None, &|| false, &mut |s| {
                snapshots.push(s.iter().map(|s| s.source.clone()).collect::<Vec<_>>())
            })
            .unwrap();
        assert_eq!(snapshots.first(), Some(&vec!["Teh".to_owned()]));
        assert_eq!(found.iter().map(|s| s.source.as_str()).collect::<Vec<_>>(), ["Teh", "due to the fact that"]);
    }

    #[test]
    fn cancellation_stops_before_the_model() {
        let (mut engine, model) = engine(FakeModel::default());
        assert_eq!(engine.suggestions("Teh cat sat.", None, &|| true, &mut |_| {}), Err(Error::Cancelled));
        assert!(model.prompts.lock().unwrap().is_empty());
    }

    #[test]
    fn spelling_skips_the_word_being_typed() {
        assert_eq!(spelling_suggestions(&FakeSpell, "Teh cat", None).len(), 1);
        assert!(spelling_suggestions(&FakeSpell, "Teh cat", Some(3)).is_empty());
    }
}
