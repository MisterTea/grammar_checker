//! Spelling from the Windows spell checker, which uses the user's languages,
//! added words, and ignored words.

use std::cell::RefCell;

use grammar_core::engine::SpellChecker;
use grammar_core::suggestion::{Category, Suggestion};
use windows::core::{Result, HSTRING, PWSTR};
use windows::Win32::Globalization::{
    GetUserDefaultLocaleName, ISpellChecker, ISpellCheckerFactory, SpellCheckerFactory,
    CORRECTIVE_ACTION_GET_SUGGESTIONS, CORRECTIVE_ACTION_REPLACE,
};
use windows::Win32::System::Com::{CoCreateInstance, CoTaskMemFree, CLSCTX_INPROC_SERVER};

use crate::system::ensure_com;

pub struct WindowsSpellChecker {
    language: String,
}

thread_local! {
    /// Spell checker objects are created per thread, so worker threads never
    /// share COM objects.
    static CHECKER: RefCell<Option<ISpellChecker>> = const { RefCell::new(None) };
}

impl WindowsSpellChecker {
    pub fn new() -> Self {
        ensure_com();
        let mut buffer = [0u16; 85];
        let length = unsafe { GetUserDefaultLocaleName(&mut buffer) };
        let preferred = String::from_utf16_lossy(&buffer[..(length.max(1) - 1) as usize]);
        let supported = |tag: &str| -> bool {
            factory().and_then(|f| unsafe { f.IsSupported(&HSTRING::from(tag)) }).map(|b| b.as_bool()).unwrap_or(false)
        };
        let language = if !preferred.is_empty() && supported(&preferred) { preferred } else { "en-US".to_owned() };
        log::info!("spell checking in {language}");
        WindowsSpellChecker { language }
    }

    fn with_checker<T>(&self, body: impl FnOnce(&ISpellChecker) -> Result<T>) -> Option<T> {
        ensure_com();
        CHECKER.with(|cell| {
            let mut cell = cell.borrow_mut();
            if cell.is_none() {
                *cell = factory().and_then(|f| unsafe { f.CreateSpellChecker(&HSTRING::from(&self.language)) }).ok();
            }
            cell.as_ref().and_then(|checker| body(checker).ok())
        })
    }
}

fn factory() -> Result<ISpellCheckerFactory> {
    unsafe { CoCreateInstance(&SpellCheckerFactory, None, CLSCTX_INPROC_SERVER) }
}

impl SpellChecker for WindowsSpellChecker {
    fn suggestions(&self, text: &str, caret: Option<i64>) -> Vec<Suggestion> {
        self.with_checker(|checker| check(checker, text, caret)).unwrap_or_default()
    }
}

fn check(checker: &ISpellChecker, text: &str, caret: Option<i64>) -> Result<Vec<Suggestion>> {
    let units: Vec<u16> = text.encode_utf16().collect();
    let errors = unsafe { checker.Check(&HSTRING::from(text))? };
    let mut found = Vec::new();
    loop {
        let mut error = None;
        if unsafe { errors.Next(&mut error) }.0 != 0 {
            break;
        }
        let Some(error) = error else { break };
        let (start, length) = unsafe { (error.StartIndex()? as usize, error.Length()? as usize) };
        if length == 0 || start + length > units.len() || is_incomplete_word(&units, start, start + length, caret) {
            continue;
        }
        let source = String::from_utf16_lossy(&units[start..start + length]);
        let action = unsafe { error.CorrectiveAction()? };
        let replacement = if action == CORRECTIVE_ACTION_REPLACE {
            take(unsafe { error.Replacement()? })
        } else if action == CORRECTIVE_ACTION_GET_SUGGESTIONS {
            first_suggestion(checker, &source)?
        } else {
            continue;
        };
        if replacement.is_empty() || replacement.to_lowercase() == source.to_lowercase() {
            continue;
        }
        found.push(Suggestion::new(
            start,
            &source,
            &replacement,
            Category::Spelling,
            1.0,
            "Misspelling found by the Windows dictionary.",
        ));
    }
    Ok(found)
}

fn first_suggestion(checker: &ISpellChecker, word: &str) -> Result<String> {
    let suggestions = unsafe { checker.Suggest(&HSTRING::from(word))? };
    let mut item = [PWSTR::null()];
    let mut fetched = 0u32;
    let status = unsafe { suggestions.Next(&mut item, Some(&mut fetched)) };
    if status.0 != 0 || fetched == 0 {
        return Ok(String::new());
    }
    Ok(take(item[0]))
}

/// Copies and frees a string the spell checker allocated.
fn take(text: PWSTR) -> String {
    if text.is_null() {
        return String::new();
    }
    let value = unsafe { text.to_string() }.unwrap_or_default();
    unsafe { CoTaskMemFree(Some(text.0 as *const _)) };
    value
}

/// A caret within a word, or directly after a word that ends the text or is
/// followed by more letters, means the user may still be typing it.
fn is_incomplete_word(units: &[u16], start: usize, end: usize, caret: Option<i64>) -> bool {
    let Some(caret) = caret.map(|c| c as usize) else { return false };
    if caret < start || caret > end {
        return false;
    }
    if caret < end || caret >= units.len() {
        return true;
    }
    char::from_u32(units[caret] as u32).is_none_or(char::is_alphanumeric)
}