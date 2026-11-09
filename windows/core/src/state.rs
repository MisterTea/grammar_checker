//! What the user can see, mirrored to a JSON file that system tests read:
//! the underlines with their screen frames, whether checking is on, and the
//! model state. Same format as the macOS app's `SystemTestStateRecorder`.

use std::fs;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use serde::Serialize;

use crate::coordinator::Overlay;
use crate::suggestion::{Rect, Suggestion};

#[derive(Serialize, Clone, Default, PartialEq)]
pub struct Underline {
    pub source: String,
    pub replacement: String,
    pub category: String,
    /// Screen coordinates in physical pixels, top-left origin.
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

/// The open suggestion card's buttons, in screen pixels.
#[derive(Serialize, Clone, Default, PartialEq)]
pub struct Card {
    pub source: String,
    pub accept: Rect,
    pub dismiss: Rect,
}

#[derive(Serialize, Clone, Default)]
#[serde(rename_all = "camelCase")]
struct State {
    card: Option<Card>,
    enabled: bool,
    model_state: String,
    sequence: u64,
    trusted: bool,
    underlines: Vec<Underline>,
}

pub struct StateFile {
    path: PathBuf,
    state: Mutex<State>,
}

impl StateFile {
    pub fn new(path: PathBuf) -> Arc<Self> {
        let file = Arc::new(StateFile { path, state: Mutex::new(State { trusted: true, ..State::default() }) });
        file.change(|_| {});
        file
    }

    fn change(&self, update: impl FnOnce(&mut State)) {
        let mut state = self.state.lock().unwrap();
        update(&mut state);
        state.sequence += 1;
        let temporary = self.path.with_extension("tmp");
        if fs::write(&temporary, serde_json::to_vec(&*state).unwrap()).is_ok() {
            let _ = fs::rename(&temporary, &self.path);
        }
    }

    pub fn set_enabled(&self, enabled: bool) {
        self.change(|s| s.enabled = enabled);
    }

    pub fn set_model_state(&self, description: String) {
        self.change(|s| s.model_state = description);
    }

    pub fn set_card(&self, card: Option<Card>) {
        self.change(|s| s.card = card);
    }

    pub fn set_underlines(&self, underlines: &[(Suggestion, Rect)]) {
        let underlines = underlines
            .iter()
            .map(|(s, r)| Underline {
                source: s.source.clone(),
                replacement: s.replacement.clone(),
                category: serde_json::to_value(s.category).unwrap().as_str().unwrap().to_owned(),
                x: r.x,
                y: r.y,
                width: r.width,
                height: r.height,
            })
            .collect();
        self.change(|s| s.underlines = underlines);
    }
}

/// Records every overlay update before passing it on.
pub struct RecordingOverlay<O: Overlay> {
    pub inner: O,
    pub file: Arc<StateFile>,
}

impl<O: Overlay> Overlay for RecordingOverlay<O> {
    fn show(&mut self, suggestions: &[(Suggestion, Rect)]) {
        self.inner.show(suggestions);
        self.file.set_underlines(suggestions);
    }

    fn clear(&mut self) {
        self.inner.clear();
        self.file.set_underlines(&[]);
    }
}
