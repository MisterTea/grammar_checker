use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;
use std::time::Duration;

use serde_json::{json, Value};

use crate::engine::Error;
use crate::prompts::{self, GRAMMAR_REWRITE, PUNCTUATION, STYLE};

/// Runs the model. `ModelManager` adds downloading and restarts.
pub trait Runtime: Send + Sync {
    fn is_ready(&self) -> bool;
    fn load(&self, model: &Path) -> Result<(), Error>;
    fn generate(&self, system: &str, prompt: &str) -> Result<String, Error>;
    fn yes_probability(&self, system: &str, prompt: &str, answer: &str, question: &str) -> Result<f64, Error>;
    fn unload(&self);
}

/// Passes that run at once; style is deferred and reuses a slot.
const PARALLEL: usize = 2;

/// An HTTP client whose errors carry the server's reply.
pub fn http_agent(timeout: Option<Duration>) -> ureq::Agent {
    let builder = ureq::Agent::config_builder().timeout_global(timeout).http_status_as_error(false);
    #[cfg(windows)]
    let builder = builder.tls_config(
        ureq::tls::TlsConfig::builder()
            .provider(ureq::tls::TlsProvider::NativeTls)
            .root_certs(ureq::tls::RootCerts::PlatformVerifier)
            .build(),
    );
    builder.build().into()
}

pub struct LlamaServer {
    executable: PathBuf,
    port: u16,
    startup_attempts: usize,
    child: Mutex<Option<Child>>,
    agent: ureq::Agent,
}

impl LlamaServer {
    pub fn new(executable: PathBuf, port: u16) -> Self {
        let agent = http_agent(Some(Duration::from_secs(180)));
        LlamaServer { executable, port, startup_attempts: 180, child: Mutex::new(None), agent }
    }

    pub fn with_startup_attempts(mut self, attempts: usize) -> Self {
        self.startup_attempts = attempts;
        self
    }

    pub fn process_id(&self) -> Option<u32> {
        self.child.lock().unwrap().as_ref().map(Child::id)
    }

    fn url(&self, path: &str) -> String {
        format!("http://127.0.0.1:{}{path}", self.port)
    }

    fn healthy(&self) -> bool {
        matches!(self.agent.get(&self.url("/health")).call(), Ok(response) if response.status() == 200)
    }

    fn complete(&self, body: Value) -> Result<Value, Error> {
        if !self.is_ready() {
            return Err(Error::failed("llama.cpp is not ready."));
        }
        let mut response = self
            .agent
            .post(&self.url("/v1/chat/completions"))
            .send_json(&body)
            .map_err(|error| Error::failed(format!("llama.cpp request failed: {error}")))?;
        let status = response.status();
        let text = response.body_mut().read_to_string().map_err(Error::failed)?;
        if status != 200 {
            return Err(Error::failed(format!("llama.cpp returned an error: {text}")));
        }
        let mut decoded: Value = serde_json::from_str(&text).map_err(Error::failed)?;
        decoded["choices"]
            .get_mut(0)
            .map(Value::take)
            .ok_or_else(|| Error::failed("The model returned an empty response."))
    }
}

impl Runtime for LlamaServer {
    fn is_ready(&self) -> bool {
        let mut child = self.child.lock().unwrap();
        matches!(child.as_mut().map(|c| c.try_wait()), Some(Ok(None)))
    }

    fn load(&self, model: &Path) -> Result<(), Error> {
        self.unload();
        if !self.executable.is_file() {
            return Err(Error::failed(format!("llama-server is missing at {}", self.executable.display())));
        }
        let mut command = Command::new(&self.executable);
        command
            .arg("--model")
            .arg(model)
            .args(["--host", "127.0.0.1", "--port", &self.port.to_string()])
            .args(["--ctx-size", &(4096 * PARALLEL).to_string(), "--n-gpu-layers", "99"])
            .args(["--parallel", &PARALLEL.to_string(), "--jinja", "--log-disable"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            command.creation_flags(CREATE_NO_WINDOW);
        }
        let child = command.spawn().map_err(|error| Error::failed(format!("could not start llama-server: {error}")))?;
        *self.child.lock().unwrap() = Some(child);

        for _ in 0..self.startup_attempts {
            if !self.is_ready() {
                self.unload();
                return Err(Error::failed("llama.cpp exited while loading the model."));
            }
            if self.healthy() {
                // Warm the concurrent correction slots first, then style.
                std::thread::scope(|scope| {
                    scope.spawn(|| self.generate(GRAMMAR_REWRITE, &crate::grammar_rewrite::user("Ready.")));
                    scope.spawn(|| self.generate(PUNCTUATION, &prompts::user("Ready.")));
                });
                let _ = self.generate(STYLE, &prompts::user("Ready."));
                return Ok(());
            }
            std::thread::sleep(Duration::from_millis(500));
        }
        self.unload();
        Err(Error::failed("llama.cpp did not become ready in time."))
    }

    fn generate(&self, system: &str, prompt: &str) -> Result<String, Error> {
        // The grammar pass answers with rewritten text; the others with JSON.
        let rewrites = system == GRAMMAR_REWRITE;
        let mut body = json!({
            "messages": [
                {"role": "system", "content": system},
                {"role": "user", "content": prompt},
            ],
            "temperature": 0,
            "max_tokens": if rewrites || system == STYLE { 256 } else { 160 },
            "chat_template_kwargs": {"enable_thinking": false},
        });
        if !rewrites {
            body["response_format"] = json!({"type": "json_object"});
        }
        let choice = self.complete(body)?;
        match choice["message"]["content"].as_str() {
            Some(content) if !content.is_empty() => Ok(content.to_owned()),
            _ => Err(Error::failed("The model returned an empty response.")),
        }
    }

    fn yes_probability(&self, system: &str, prompt: &str, answer: &str, question: &str) -> Result<f64, Error> {
        let choice = self.complete(json!({
            "messages": [
                {"role": "system", "content": system},
                {"role": "user", "content": prompt},
                {"role": "assistant", "content": answer},
                {"role": "user", "content": question},
            ],
            "temperature": 0,
            "max_tokens": 1,
            "logprobs": true,
            "top_logprobs": 10,
            "chat_template_kwargs": {"enable_thinking": false},
        }))?;
        let top = choice["logprobs"]["content"][0]["top_logprobs"].as_array().cloned().unwrap_or_default();
        let probability = |word: &str| -> f64 {
            top.iter()
                .filter(|item| item["token"].as_str().map(|t| t.trim().to_lowercase()) == Some(word.to_owned()))
                .filter_map(|item| item["logprob"].as_f64())
                .map(f64::exp)
                .sum()
        };
        let (yes, no) = (probability("yes"), probability("no"));
        Ok(if yes + no > 0.0 { yes / (yes + no) } else { 0.0 })
    }

    fn unload(&self) {
        if let Some(mut child) = self.child.lock().unwrap().take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

impl Drop for LlamaServer {
    fn drop(&mut self) {
        self.unload();
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::fs;

    /// The macOS unit tests' stand-in for llama-server.
    fn fake_server() -> PathBuf {
        let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../macos/Tests/Unit/fake-llama-server.py");
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
        path
    }

    fn model(mode: &str) -> PathBuf {
        let directory = std::env::temp_dir().join(format!("grammar-core-{}-{mode}", std::process::id()));
        fs::create_dir_all(&directory).unwrap();
        let path = directory.join(format!("{mode}.gguf"));
        fs::write(&path, format!("{mode}\n")).unwrap();
        path
    }

    fn server() -> LlamaServer {
        let port = 41_000 + (std::process::id() % 8_000) as u16 + rand_offset();
        LlamaServer::new(fake_server(), port).with_startup_attempts(40)
    }

    fn rand_offset() -> u16 {
        use std::sync::atomic::{AtomicU16, Ordering};
        static NEXT: AtomicU16 = AtomicU16::new(0);
        NEXT.fetch_add(1, Ordering::Relaxed) * 7
    }

    #[test]
    fn sends_deterministic_requests_and_reads_the_follow_up() {
        let server = server();
        let model = model("ok");
        server.load(&model).unwrap();
        assert!(server.is_ready());
        let log = fs::read_to_string(format!("{}.log", model.display())).unwrap();
        assert_eq!(log.lines().count(), 3, "every pass is warmed");

        let echoed: Value = serde_json::from_str(&server.generate("SYSTEM", "USER").unwrap()).unwrap();
        assert_eq!(echoed["temperature"], 0);
        assert_eq!(echoed["max_tokens"], 160);
        assert_eq!(echoed["response_format"]["type"], "json_object");
        assert_eq!(echoed["chat_template_kwargs"]["enable_thinking"], false);

        let rewrite: Value = serde_json::from_str(&server.generate(GRAMMAR_REWRITE, "USER").unwrap()).unwrap();
        assert_eq!(rewrite["max_tokens"], 256);
        assert!(rewrite.get("response_format").is_none());

        let probability = server.yes_probability("SYSTEM", "USER", "REWRITE", "BETTER?").unwrap();
        assert!((probability - 0.8).abs() < 1e-6);

        let pid = server.process_id().unwrap();
        server.unload();
        assert!(!server.is_ready());
        assert!(std::process::Command::new("kill").args(["-0", &pid.to_string()]).status().map(|s| !s.success()).unwrap());
    }

    #[test]
    fn reports_server_errors_and_early_exits() {
        let server = server();
        server.load(&model("error")).unwrap();
        let error = server.generate("s", "p").unwrap_err();
        assert_eq!(error, Error::failed(r#"llama.cpp returned an error: {"error":"boom"}"#));
        assert_eq!(server.load(&model("exit")), Err(Error::failed("llama.cpp exited while loading the model.")));
    }
}
