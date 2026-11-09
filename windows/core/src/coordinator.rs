//! Decides what is shown for the focused field. Runs on one thread, which
//! owns every UI Automation object; checks run on worker threads that only
//! see text, and report back through `Command`s.

use std::collections::hash_map::DefaultHasher;
use std::collections::{HashMap, HashSet};
use std::hash::{Hash, Hasher};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use crate::carryover;
use crate::engine::{self, Engine, Error, SpellChecker};
use crate::suggestion::{Rect, Suggestion};
use crate::text::{replaced, slice, utf16_len};

/// The focused text field of another application.
pub trait Field {
    /// Identifies the element across reads.
    fn key(&self) -> String;
    fn text(&self) -> Option<String>;
    /// UTF-16 offset of the insertion point.
    fn caret(&self) -> Option<i64>;
    /// Screen bounds of a UTF-16 range, in physical pixels.
    fn bounds(&self, start: i64, length: i64) -> Option<Rect>;
    /// Selects the range and types the replacement, as a user would.
    fn select_and_type(&self, start: i64, length: i64, replacement: &str) -> bool;
    fn set_text(&self, text: &str) -> bool;
    fn set_caret(&self, offset: i64);
}

pub trait Desktop {
    type Field: Field;
    /// The foreground application's executable name, such as "notepad.exe".
    fn foreground_app(&self) -> Option<String>;
    /// The focused field, if it is editable text that is not a password.
    fn focused_field(&self) -> Option<Self::Field>;
}

pub trait Overlay {
    fn show(&mut self, suggestions: &[(Suggestion, Rect)]);
    fn clear(&mut self);
}

/// The checking pipeline as the coordinator sees it.
pub trait Checker: Send + Sync + 'static {
    fn spelling(&self, text: &str, caret: Option<i64>) -> Vec<Suggestion>;
    fn is_ready(&self) -> bool;
    fn suggestions(
        &self,
        text: &str,
        caret: Option<i64>,
        cancelled: &dyn Fn() -> bool,
        on_progress: &mut dyn FnMut(&[Suggestion]),
    ) -> Result<Vec<Suggestion>, Error>;
}

pub struct EngineChecker {
    engine: Mutex<Engine>,
    spell: Arc<dyn SpellChecker>,
    ready: Box<dyn Fn() -> bool + Send + Sync>,
}

impl EngineChecker {
    pub fn new(engine: Engine, spell: Arc<dyn SpellChecker>, ready: Box<dyn Fn() -> bool + Send + Sync>) -> Self {
        EngineChecker { engine: Mutex::new(engine), spell, ready }
    }
}

impl Checker for EngineChecker {
    fn spelling(&self, text: &str, caret: Option<i64>) -> Vec<Suggestion> {
        engine::spelling_suggestions(&*self.spell, text, caret)
    }

    fn is_ready(&self) -> bool {
        (self.ready)()
    }

    fn suggestions(
        &self,
        text: &str,
        caret: Option<i64>,
        cancelled: &dyn Fn() -> bool,
        on_progress: &mut dyn FnMut(&[Suggestion]),
    ) -> Result<Vec<Suggestion>, Error> {
        self.engine.lock().unwrap().suggestions(text, caret, cancelled, on_progress)
    }
}

pub enum Outcome {
    Done(Vec<Suggestion>),
    NotReady,
    Cancelled,
    Failed(String),
}

pub enum Command {
    Poll,
    /// Re-evaluates the field, for example after the turned-off apps change.
    Refresh,
    SetRunning(bool),
    Accept(String),
    Dismiss(String),
    Partial { generation: u64, text: String, suggestions: Vec<Suggestion> },
    Finished { generation: u64, text: String, outcome: Outcome },
    Quit,
}

#[derive(Clone)]
pub struct Timing {
    pub poll_interval: Duration,
    pub check_delay: Duration,
}

impl Default for Timing {
    fn default() -> Self {
        Timing { poll_interval: Duration::from_millis(450), check_delay: Duration::from_millis(1_100) }
    }
}

#[derive(Clone)]
struct Displayed {
    text: String,
    shown: Vec<Suggestion>,
    dismissed: Vec<Suggestion>,
}

impl Displayed {
    fn carried(self, text: &str) -> Displayed {
        if self.text == text {
            return self;
        }
        Displayed {
            shown: carryover::carry(&self.shown, &self.text, text),
            dismissed: carryover::carry(&self.dismissed, &self.text, text),
            text: text.to_owned(),
        }
    }
}

pub struct Coordinator<D: Desktop, O: Overlay> {
    desktop: D,
    overlay: O,
    checker: Arc<dyn Checker>,
    is_disabled: Box<dyn Fn(&str) -> bool>,
    sender: Sender<Command>,
    timing: Timing,
    running: bool,
    focused: Option<D::Field>,
    /// Suggestions on screen for the focused field. Each check only adds to
    /// them; they leave when an edit touches them, they are accepted or
    /// dismissed, or focus moves.
    displayed: Option<Displayed>,
    /// Dismissals for fields that lost focus, keyed by text fingerprint.
    saved_dismissals: HashMap<u64, Vec<Suggestion>>,
    last_checked: Option<u64>,
    pending: Option<u64>,
    generation: u64,
    cancel: Arc<AtomicBool>,
    last_diagnostic: String,
}

impl<D: Desktop, O: Overlay> Coordinator<D, O> {
    pub fn new(
        desktop: D,
        overlay: O,
        checker: Arc<dyn Checker>,
        is_disabled: Box<dyn Fn(&str) -> bool>,
        sender: Sender<Command>,
        timing: Timing,
    ) -> Self {
        Coordinator {
            desktop,
            overlay,
            checker,
            is_disabled,
            sender,
            timing,
            running: false,
            focused: None,
            displayed: None,
            saved_dismissals: HashMap::new(),
            last_checked: None,
            pending: None,
            generation: 0,
            cancel: Arc::new(AtomicBool::new(false)),
            last_diagnostic: String::new(),
        }
    }

    /// Handles commands until `Quit`, polling the focused field meanwhile.
    pub fn run(mut self, receiver: Receiver<Command>) {
        let mut next_poll = Instant::now();
        loop {
            let wait = next_poll.saturating_duration_since(Instant::now());
            match receiver.recv_timeout(wait) {
                Ok(Command::Quit) | Err(RecvTimeoutError::Disconnected) => break,
                Ok(command) => self.handle(command),
                Err(RecvTimeoutError::Timeout) => {
                    self.handle(Command::Poll);
                    next_poll = Instant::now() + self.timing.poll_interval;
                }
            }
        }
        self.set_running(false);
    }

    pub fn handle(&mut self, command: Command) {
        match command {
            Command::Poll => self.refresh(false),
            Command::Refresh => {
                self.reset();
                self.refresh(false);
            }
            Command::SetRunning(running) => self.set_running(running),
            Command::Accept(id) => self.accept(&id),
            Command::Dismiss(id) => self.dismiss(&id),
            Command::Partial { generation, text, suggestions } => {
                if generation == self.generation {
                    self.render(&suggestions, &text, true);
                }
            }
            Command::Finished { generation, text, outcome } => {
                if generation == self.generation {
                    self.finished(&text, outcome);
                }
            }
            Command::Quit => {}
        }
    }

    fn set_running(&mut self, running: bool) {
        self.running = running;
        if running {
            self.refresh(false);
        } else {
            self.cancel_check();
            self.reset();
        }
    }

    fn cancel_check(&mut self) {
        self.cancel.store(true, Ordering::SeqCst);
        self.generation += 1;
    }

    fn reset(&mut self) {
        if let Some(displayed) = self.displayed.take() {
            if !displayed.dismissed.is_empty() {
                self.saved_dismissals.insert(fingerprint(&displayed.text), displayed.dismissed);
            }
        }
        if self.focused.take().is_some() {
            self.cancel_check();
        }
        self.last_checked = None;
        self.pending = None;
        self.overlay.clear();
    }

    fn refresh(&mut self, force: bool) {
        if !self.running {
            self.overlay.clear();
            return;
        }
        let Some(app) = self.desktop.foreground_app() else {
            self.reset();
            return;
        };
        if (self.is_disabled)(&app) {
            self.diagnose("checking is turned off for this application");
            self.reset();
            return;
        }
        let Some(field) = self.desktop.focused_field() else {
            self.diagnose("no supported focused editable field");
            self.reset();
            return;
        };
        let text = match field.text() {
            None => Err("the focused field's text can't be read"),
            Some(text) if utf16_len(&text) > engine::MAX_TEXT_LENGTH => Err("the focused field's text is too long"),
            Some(text) if !text.chars().any(|c| !c.is_whitespace() && !is_format(c)) => {
                Err("the focused field is empty")
            }
            Some(text) => Ok(text),
        };
        let text = match text {
            Ok(text) => text,
            Err(reason) => {
                self.diagnose(reason);
                self.reset();
                return;
            }
        };
        if self.focused.as_ref().map(Field::key) != Some(field.key()) {
            self.reset();
            self.focused = Some(field);
        }
        self.diagnose("observing supported focused field");
        // Also repositions underlines after scrolling or window moves.
        self.render(&[], &text, false);
        let print = fingerprint(&text);
        if force || (Some(print) != self.last_checked && Some(print) != self.pending) {
            self.schedule(text, print);
        }
    }

    fn schedule(&mut self, text: String, print: u64) {
        self.cancel_check();
        let cancel = Arc::new(AtomicBool::new(false));
        self.cancel = cancel.clone();
        self.pending = Some(print);
        let generation = self.generation;
        let caret = self.focused.as_ref().and_then(Field::caret);
        let (checker, sender, delay) = (self.checker.clone(), self.sender.clone(), self.timing.check_delay);
        std::thread::spawn(move || {
            let cancelled = || cancel.load(Ordering::SeqCst);
            let partial = |suggestions: &[Suggestion]| Command::Partial {
                generation,
                text: text.clone(),
                suggestions: suggestions.to_vec(),
            };
            let _ = sender.send(partial(&checker.spelling(&text, caret)));
            let deadline = Instant::now() + delay;
            while Instant::now() < deadline {
                if cancelled() {
                    return;
                }
                std::thread::sleep(Duration::from_millis(25).min(delay));
            }
            let outcome = if !checker.is_ready() {
                Outcome::NotReady
            } else {
                let mut on_progress = |found: &[Suggestion]| {
                    if !cancelled() {
                        let _ = sender.send(partial(found));
                    }
                };
                match checker.suggestions(&text, caret, &cancelled, &mut on_progress) {
                    Ok(found) => Outcome::Done(found),
                    Err(Error::Cancelled) => Outcome::Cancelled,
                    Err(Error::Failed(message)) => Outcome::Failed(message),
                }
            };
            let _ = sender.send(Command::Finished { generation, text, outcome });
        });
    }

    fn finished(&mut self, text: &str, outcome: Outcome) {
        self.pending = None;
        match outcome {
            Outcome::Done(found) => {
                if self.render(&found, text, true) {
                    self.last_checked = Some(fingerprint(text));
                } else {
                    self.displayed = None;
                    self.overlay.clear();
                }
            }
            Outcome::NotReady | Outcome::Cancelled => {}
            Outcome::Failed(message) => {
                self.diagnose(&format!("suggestion check failed: {message}"));
                self.last_checked = Some(fingerprint(text));
            }
        }
    }

    /// Draws `suggestions` added to those already shown for `text`. Returns
    /// false without drawing when the field changed since `text` was read.
    fn render(&mut self, suggestions: &[Suggestion], text: &str, verify: bool) -> bool {
        let Some(field) = &self.focused else { return false };
        if verify && field.text().as_deref() != Some(text) {
            return false;
        }
        let mut state = match self.displayed.take() {
            Some(displayed) => displayed.carried(text),
            None => Displayed {
                text: text.to_owned(),
                shown: Vec::new(),
                dismissed: self.saved_dismissals.get(&fingerprint(text)).cloned().unwrap_or_default(),
            },
        };
        let hidden: HashSet<String> = state.dismissed.iter().map(Suggestion::id).collect();
        let fresh: Vec<Suggestion> = suggestions.iter().filter(|s| !hidden.contains(&s.id())).cloned().collect();
        state.shown = carryover::merge(&state.shown, &fresh);
        let positioned: Vec<(Suggestion, Rect)> = state
            .shown
            .iter()
            .filter_map(|s| field.bounds(s.start, s.length).map(|rect| (s.clone(), rect)))
            .collect();
        self.displayed = Some(state);
        self.overlay.show(&positioned);
        true
    }

    fn rerender(&mut self) {
        if let Some(text) = self.displayed.as_ref().map(|d| d.text.clone()) {
            self.render(&[], &text, false);
        }
    }

    fn dismiss(&mut self, id: &str) {
        let Some(displayed) = &mut self.displayed else { return };
        if let Some(index) = displayed.shown.iter().position(|s| s.id() == id) {
            let suggestion = displayed.shown.remove(index);
            displayed.dismissed.push(suggestion);
        }
        self.rerender();
    }

    fn accept(&mut self, id: &str) {
        let Some(suggestion) = self.displayed.as_ref().and_then(|d| d.shown.iter().find(|s| s.id() == id).cloned())
        else {
            return;
        };
        let Some(field) = &self.focused else { return };
        let current = field.text().unwrap_or_default();
        let (start, length) = (suggestion.start.max(0) as usize, suggestion.length.max(0) as usize);
        if slice(&current, start, length) != Some(suggestion.source.as_str()) {
            self.diagnose("accept skipped: field text no longer matches the suggestion");
            self.overlay.clear();
            return;
        }
        let updated = replaced(&current, start, length, &suggestion.replacement).unwrap_or_default();
        if field.select_and_type(suggestion.start, suggestion.length, &suggestion.replacement) {
            self.diagnose("accepted suggestion via typed input");
        } else if field.set_text(&updated) {
            field.set_caret(suggestion.start + utf16_len(&suggestion.replacement) as i64);
            self.diagnose("accepted suggestion via value replacement");
        } else {
            self.diagnose("accept failed: the focused field rejected the replacement");
            return;
        }
        // Typed input arrives asynchronously; the next poll sees the result.
        if let Some(displayed) = &mut self.displayed {
            displayed.shown.retain(|s| s.id() != id);
        }
        self.rerender();
        self.last_checked = None;
        self.pending = None;
    }

    fn diagnose(&mut self, message: &str) {
        if message != self.last_diagnostic {
            log::info!("{message}");
            self.last_diagnostic = message.to_owned();
        }
    }
}

fn is_format(c: char) -> bool {
    matches!(c, '\u{200B}'..='\u{200F}' | '\u{2060}'..='\u{2064}' | '\u{FEFF}' | '\u{00AD}')
}

fn fingerprint(text: &str) -> u64 {
    let mut hasher = DefaultHasher::new();
    text.hash(&mut hasher);
    hasher.finish()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::suggestion::Category;
    use std::cell::RefCell;
    use std::rc::Rc;
    use std::sync::mpsc;

    #[derive(Default)]
    struct World {
        app: Option<String>,
        key: String,
        text: Option<String>,
        typed: Vec<(i64, i64, String)>,
        shown: Vec<Vec<String>>,
        clears: usize,
    }

    #[derive(Clone)]
    struct FakeField(Rc<RefCell<World>>);

    impl Field for FakeField {
        fn key(&self) -> String {
            self.0.borrow().key.clone()
        }
        fn text(&self) -> Option<String> {
            self.0.borrow().text.clone()
        }
        fn caret(&self) -> Option<i64> {
            None
        }
        fn bounds(&self, start: i64, length: i64) -> Option<Rect> {
            Some(Rect { x: start as f64 * 8.0, y: 0.0, width: length as f64 * 8.0, height: 16.0 })
        }
        fn select_and_type(&self, start: i64, length: i64, replacement: &str) -> bool {
            let mut world = self.0.borrow_mut();
            world.typed.push((start, length, replacement.to_owned()));
            let text = world.text.clone().unwrap();
            world.text = replaced(&text, start as usize, length as usize, replacement);
            true
        }
        fn set_text(&self, _: &str) -> bool {
            false
        }
        fn set_caret(&self, _: i64) {}
    }

    struct FakeDesktop(Rc<RefCell<World>>);

    impl Desktop for FakeDesktop {
        type Field = FakeField;
        fn foreground_app(&self) -> Option<String> {
            self.0.borrow().app.clone()
        }
        fn focused_field(&self) -> Option<FakeField> {
            self.0.borrow().text.as_ref().map(|_| FakeField(self.0.clone()))
        }
    }

    struct FakeOverlay(Rc<RefCell<World>>);

    impl Overlay for FakeOverlay {
        fn show(&mut self, suggestions: &[(Suggestion, Rect)]) {
            self.0.borrow_mut().shown.push(suggestions.iter().map(|(s, _)| s.source.clone()).collect());
        }
        fn clear(&mut self) {
            self.0.borrow_mut().clears += 1;
        }
    }

    /// Flags "go" as grammar and "Teh" as spelling.
    struct FakeChecker {
        ready: bool,
        calls: Mutex<usize>,
    }

    fn find(text: &str, word: &str, replacement: &str, category: Category) -> Option<Suggestion> {
        text.find(word).map(|at| Suggestion::new(utf16_len(&text[..at]), word, replacement, category, 1.0, ""))
    }

    impl Checker for FakeChecker {
        fn spelling(&self, text: &str, _: Option<i64>) -> Vec<Suggestion> {
            find(text, "Teh", "The", Category::Spelling).into_iter().collect()
        }
        fn is_ready(&self) -> bool {
            self.ready
        }
        fn suggestions(
            &self,
            text: &str,
            caret: Option<i64>,
            _: &dyn Fn() -> bool,
            _: &mut dyn FnMut(&[Suggestion]),
        ) -> Result<Vec<Suggestion>, Error> {
            *self.calls.lock().unwrap() += 1;
            let mut found = self.spelling(text, caret);
            found.extend(find(text, " go ", " goes ", Category::Grammar));
            Ok(found)
        }
    }

    struct Harness {
        world: Rc<RefCell<World>>,
        coordinator: Coordinator<FakeDesktop, FakeOverlay>,
        receiver: Receiver<Command>,
        checker: Arc<FakeChecker>,
    }

    impl Harness {
        fn new(ready: bool, disabled: &'static str) -> Self {
            let world = Rc::new(RefCell::new(World {
                app: Some("notepad.exe".into()),
                key: "field-1".into(),
                ..World::default()
            }));
            let (sender, receiver) = mpsc::channel();
            let checker = Arc::new(FakeChecker { ready, calls: Mutex::new(0) });
            let coordinator = Coordinator::new(
                FakeDesktop(world.clone()),
                FakeOverlay(world.clone()),
                checker.clone(),
                Box::new(move |app| app == disabled),
                sender,
                Timing { poll_interval: Duration::from_millis(10), check_delay: Duration::from_millis(1) },
            );
            Harness { world, coordinator, receiver, checker }
        }

        fn type_text(&mut self, text: &str) {
            self.world.borrow_mut().text = Some(text.into());
            self.coordinator.handle(Command::Poll);
        }

        /// Handles worker messages until a check finishes.
        fn settle(&mut self) {
            loop {
                let command = self.receiver.recv_timeout(Duration::from_secs(5)).expect("check finished");
                let done = matches!(command, Command::Finished { generation, .. } if generation == self.coordinator.generation);
                self.coordinator.handle(command);
                if done {
                    return;
                }
            }
        }

        fn last_shown(&self) -> Vec<String> {
            self.world.borrow().shown.last().cloned().unwrap_or_default()
        }

        fn id_of(&self, source: &str) -> String {
            let displayed = self.coordinator.displayed.as_ref().unwrap();
            displayed.shown.iter().find(|s| s.source == source).unwrap().id()
        }
    }

    #[test]
    fn shows_spelling_then_model_suggestions_and_skips_rechecks() {
        let mut harness = Harness::new(true, "");
        harness.coordinator.handle(Command::SetRunning(true));
        harness.type_text("Teh dogs go home.");
        harness.settle();
        assert_eq!(harness.last_shown(), ["Teh", " go "]);
        harness.coordinator.handle(Command::Poll);
        assert!(harness.receiver.recv_timeout(Duration::from_millis(50)).is_err(), "unchanged text is not rechecked");
        assert_eq!(*harness.checker.calls.lock().unwrap(), 1);
    }

    #[test]
    fn without_a_model_only_spelling_is_shown() {
        let mut harness = Harness::new(false, "");
        harness.coordinator.handle(Command::SetRunning(true));
        harness.type_text("Teh dogs go home.");
        harness.settle();
        assert_eq!(harness.last_shown(), ["Teh"]);
        assert_eq!(*harness.checker.calls.lock().unwrap(), 0);
    }

    #[test]
    fn accept_types_the_replacement_and_dismiss_hides_it() {
        let mut harness = Harness::new(true, "");
        harness.coordinator.handle(Command::SetRunning(true));
        harness.type_text("Teh dogs go home.");
        harness.settle();
        let teh = harness.id_of("Teh");
        harness.coordinator.handle(Command::Accept(teh));
        assert_eq!(harness.world.borrow().typed, [(0, 3, "The".to_owned())]);
        assert_eq!(harness.last_shown(), [" go "]);

        let go = harness.id_of(" go ");
        harness.coordinator.handle(Command::Dismiss(go));
        assert!(harness.last_shown().is_empty());
        harness.coordinator.handle(Command::Poll);
        harness.settle();
        assert!(harness.last_shown().is_empty(), "a dismissed suggestion stays hidden after rechecking");
    }

    #[test]
    fn stale_results_are_dropped_when_the_text_changes() {
        let mut harness = Harness::new(true, "");
        harness.coordinator.handle(Command::SetRunning(true));
        harness.type_text("Teh dogs go home.");
        harness.world.borrow_mut().text = Some("The dogs run home.".into());
        harness.coordinator.handle(Command::Poll);
        harness.settle();
        assert!(harness.last_shown().is_empty());
    }

    #[test]
    fn turned_off_apps_and_stopping_clear_the_overlay() {
        let mut harness = Harness::new(true, "word.exe");
        harness.coordinator.handle(Command::SetRunning(true));
        harness.type_text("Teh dogs go home.");
        harness.settle();
        harness.world.borrow_mut().app = Some("word.exe".into());
        let clears = harness.world.borrow().clears;
        harness.coordinator.handle(Command::Poll);
        assert!(harness.world.borrow().clears > clears);
        assert!(harness.coordinator.displayed.is_none());

        harness.world.borrow_mut().app = Some("notepad.exe".into());
        harness.coordinator.handle(Command::SetRunning(false));
        harness.coordinator.handle(Command::Poll);
        assert!(harness.coordinator.focused.is_none());
    }
}
