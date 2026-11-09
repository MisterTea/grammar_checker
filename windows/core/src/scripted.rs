//! A stand-in for llama-server that lets system tests drive the real app.
//! Reads the same script format as the macOS app's `ScriptedRuntime`:
//! each request is answered by the first rule whose pass matches and whose
//! `contains` text appears in the prompt; unmatched requests get no edits.

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::Duration;

use regex::Regex;
use serde::{Deserialize, Serialize};

use crate::engine::Error;
use crate::prompts::{GRAMMAR_REWRITE, PUNCTUATION, STYLE};
use crate::runtime::Runtime;

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub struct Script {
    #[serde(default)]
    pub rules: Vec<Rule>,
    pub load_delay_ms: Option<u64>,
    pub load_error: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Rule {
    /// "grammar", "punctuation", or "style". "corrections" matches every
    /// pass except style, and no pass matches every pass.
    pub pass: Option<String>,
    pub contains: String,
    pub edits: Option<Vec<Edit>>,
    pub error: Option<String>,
    pub delay_ms: Option<u64>,
}

#[derive(Deserialize, Serialize, Clone)]
pub struct Edit {
    pub source: String,
    pub replacement: String,
    pub category: String,
    pub confidence: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rationale: Option<String>,
}

pub struct ScriptedRuntime {
    script: PathBuf,
    request_log: Option<PathBuf>,
    ready: AtomicBool,
    log_lock: Mutex<()>,
}

impl ScriptedRuntime {
    pub fn new(script: PathBuf, request_log: Option<PathBuf>) -> Self {
        ScriptedRuntime { script, request_log, ready: AtomicBool::new(false), log_lock: Mutex::new(()) }
    }

    fn load_script(&self) -> Result<Script, Error> {
        let data = fs::read(&self.script).map_err(Error::failed)?;
        serde_json::from_slice(&data).map_err(Error::failed)
    }

    fn log(&self, line: &str) {
        let Some(path) = &self.request_log else { return };
        let _guard = self.log_lock.lock().unwrap();
        if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(path) {
            let _ = writeln!(file, "{line}");
        }
    }

    /// The grammar pass expects rewritten text: the edits applied to whole
    /// words of `text`.
    pub fn rewrite(text: &str, edits: &[Edit]) -> String {
        let mut rewritten = text.to_owned();
        for edit in edits {
            // `regex` has no lookbehind, so match the boundary characters too.
            let word = Regex::new(&format!(r"(^|[^\w])({})($|[^\w])", regex::escape(&edit.source))).unwrap();
            if let Some(found) = word.captures(&rewritten).and_then(|c| c.get(2)) {
                rewritten.replace_range(found.range(), &edit.replacement);
            }
        }
        rewritten
    }
}

fn pass_name(system: &str) -> &'static str {
    match system {
        s if s == PUNCTUATION => "punctuation",
        s if s == STYLE => "style",
        _ => "grammar",
    }
}

impl Runtime for ScriptedRuntime {
    fn is_ready(&self) -> bool {
        self.ready.load(Ordering::SeqCst)
    }

    fn load(&self, _model: &Path) -> Result<(), Error> {
        let script = self.load_script()?;
        if let Some(delay) = script.load_delay_ms {
            std::thread::sleep(Duration::from_millis(delay));
        }
        if let Some(error) = script.load_error {
            return Err(Error::Failed(error));
        }
        self.ready.store(true, Ordering::SeqCst);
        Ok(())
    }

    fn generate(&self, system: &str, prompt: &str) -> Result<String, Error> {
        if !self.is_ready() {
            return Err(Error::failed("scripted runtime is not loaded"));
        }
        let pass = pass_name(system);
        self.log(&format!("{pass}\t{}", prompt.replace('\n', "\\n")));
        let script = self.load_script()?;
        let rule = script.rules.iter().find(|rule| {
            let named = match rule.pass.as_deref() {
                None => true,
                Some("corrections") => pass != "style",
                Some(name) => name == pass,
            };
            named && prompt.contains(&rule.contains)
        });
        if let Some(delay) = rule.and_then(|r| r.delay_ms) {
            std::thread::sleep(Duration::from_millis(delay));
        }
        if let Some(error) = rule.and_then(|r| r.error.clone()) {
            return Err(Error::Failed(error));
        }
        let edits = rule.and_then(|r| r.edits.clone()).unwrap_or_default();
        if system == GRAMMAR_REWRITE {
            let text = prompt.strip_prefix(&crate::grammar_rewrite::user("")).unwrap_or(prompt);
            return Ok(Self::rewrite(text, &edits));
        }
        Ok(serde_json::json!({ "edits": edits }).to_string())
    }

    /// Scripted runtimes approve every rewrite.
    fn yes_probability(&self, _: &str, _: &str, _: &str, _: &str) -> Result<f64, Error> {
        Ok(1.0)
    }

    fn unload(&self) {
        self.ready.store(false, Ordering::SeqCst);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::prompts;

    fn runtime(script: &str) -> (ScriptedRuntime, PathBuf) {
        let directory = std::env::temp_dir().join(format!("grammar-scripted-{}-{}", std::process::id(), script.len()));
        fs::create_dir_all(&directory).unwrap();
        let path = directory.join("script.json");
        fs::write(&path, script).unwrap();
        let log = directory.join("requests.log");
        let _ = fs::remove_file(&log);
        let runtime = ScriptedRuntime::new(path, Some(log.clone()));
        runtime.load(Path::new("unused")).unwrap();
        (runtime, log)
    }

    #[test]
    fn answers_by_pass_and_rewrites_whole_words_for_grammar() {
        let (runtime, log) = runtime(
            r#"{"rules":[
                {"pass":"grammar","contains":"She go","edits":[{"source":"go","replacement":"goes","category":"grammar","confidence":0.99}]},
                {"pass":"corrections","contains":"wait","edits":[{"source":", please","replacement":". Please","category":"punctuation","confidence":0.95}]}
            ]}"#,
        );
        let text = "She goes and She go, please wait.";
        let rewrite = runtime.generate(GRAMMAR_REWRITE, &crate::grammar_rewrite::user(text)).unwrap();
        assert_eq!(rewrite, "She goes and She goes, please wait.");
        let punctuation = runtime.generate(PUNCTUATION, &prompts::user("please wait")).unwrap();
        assert!(punctuation.contains(r#""replacement":". Please""#));
        assert_eq!(runtime.generate(STYLE, &prompts::user("please wait")).unwrap(), r#"{"edits":[]}"#);
        let logged = fs::read_to_string(log).unwrap();
        assert!(logged.starts_with("grammar\tText: She goes"));
        assert_eq!(logged.lines().count(), 3);
    }

    #[test]
    fn reports_scripted_load_errors() {
        let (runtime, _) = runtime(r#"{"rules":[]}"#);
        fs::write(&runtime.script, r#"{"loadError":"no GPU"}"#).unwrap();
        assert_eq!(runtime.load(Path::new("unused")), Err(Error::failed("no GPU")));
    }
}
