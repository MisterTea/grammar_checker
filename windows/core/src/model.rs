use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};

use sha2::{Digest, Sha256};

use crate::engine::{Error, Model};
use crate::runtime::Runtime;

pub const MODEL_FILE_NAME: &str = "gemma-4-E2B-it-Q4_K_M.gguf";
pub const MODEL_URL: &str = "https://huggingface.co/unsloth/gemma-4-E2B-it-GGUF/resolve/0314792d7f1f7e229411f620751375812bb9faf2/gemma-4-E2B-it-Q4_K_M.gguf";
pub const MODEL_SHA256: &str = "740185b21d22ceb83a11c3aa62ad5842ef32c70f6096d756bbee85a1e4ec34b8";

#[derive(Clone, Debug, PartialEq)]
pub enum ModelState {
    Unavailable,
    Downloading(f64),
    Verifying,
    Loading,
    Ready,
    Disabled,
    Failed(String),
}

impl ModelState {
    pub fn description(&self) -> String {
        match self {
            ModelState::Unavailable => "Model not downloaded".into(),
            ModelState::Downloading(progress) => format!("Downloading model… {:.0}%", progress * 100.0),
            ModelState::Verifying => "Verifying model…".into(),
            ModelState::Loading => "Loading model…".into(),
            ModelState::Ready => "Ready".into(),
            ModelState::Disabled => "Model unloaded".into(),
            ModelState::Failed(message) => format!("Model error: {message}"),
        }
    }
}

/// Downloads, verifies, loads, and restarts the model.
pub struct ModelManager {
    runtime: Box<dyn Runtime>,
    model_path: PathBuf,
    source_url: String,
    expected_sha256: String,
    /// A scripted runtime needs no downloaded model.
    needs_file: bool,
    state: Mutex<ModelState>,
    cancel: AtomicBool,
    restart: Mutex<()>,
    on_change: Box<dyn Fn(&ModelState) + Send + Sync>,
}

impl ModelManager {
    fn build(runtime: Box<dyn Runtime>, directory: &Path, on_change: Box<dyn Fn(&ModelState) + Send + Sync>) -> Self {
        ModelManager {
            runtime,
            model_path: directory.join(MODEL_FILE_NAME),
            source_url: MODEL_URL.into(),
            expected_sha256: MODEL_SHA256.into(),
            needs_file: true,
            state: Mutex::new(ModelState::Unavailable),
            cancel: AtomicBool::new(false),
            restart: Mutex::new(()),
            on_change,
        }
    }

    pub fn new(runtime: Box<dyn Runtime>, directory: &Path, on_change: Box<dyn Fn(&ModelState) + Send + Sync>) -> Arc<Self> {
        Arc::new(Self::build(runtime, directory, on_change))
    }

    pub fn scripted(runtime: Box<dyn Runtime>, on_change: Box<dyn Fn(&ModelState) + Send + Sync>) -> Arc<Self> {
        Arc::new(ModelManager { needs_file: false, ..Self::build(runtime, &std::env::temp_dir(), on_change) })
    }

    #[cfg(test)]
    fn with_source(runtime: Box<dyn Runtime>, directory: &Path, url: String, sha256: &str) -> Arc<Self> {
        Arc::new(ModelManager {
            source_url: url,
            expected_sha256: sha256.into(),
            ..Self::build(runtime, directory, Box::new(|_| {}))
        })
    }

    pub fn state(&self) -> ModelState {
        self.state.lock().unwrap().clone()
    }

    fn set_state(&self, state: ModelState) {
        *self.state.lock().unwrap() = state.clone();
        (self.on_change)(&state);
    }

    pub fn is_ready(&self) -> bool {
        self.state() == ModelState::Ready
    }

    pub fn model_exists(&self) -> bool {
        self.model_path.is_file()
    }

    /// Downloads the model if needed, verifies it, and loads it. Blocks.
    pub fn prepare(&self, force_download: bool) {
        self.cancel.store(false, Ordering::SeqCst);
        let result = (|| {
            if self.needs_file {
                if force_download || !self.model_exists() {
                    self.runtime.unload();
                    self.download()?;
                } else if sha256(&self.model_path)? != self.expected_sha256 {
                    let _ = fs::remove_file(&self.model_path);
                    return Err(Error::failed("The model checksum did not match. Download it again."));
                }
            }
            self.check_cancelled()?;
            self.set_state(ModelState::Loading);
            self.runtime.load(&self.model_path)?;
            if self.cancel.load(Ordering::SeqCst) {
                self.runtime.unload();
                return Err(Error::Cancelled);
            }
            Ok(())
        })();
        match result {
            Ok(()) => self.set_state(ModelState::Ready),
            Err(Error::Cancelled) => self.set_state(ModelState::Disabled),
            Err(Error::Failed(message)) => self.set_state(ModelState::Failed(message)),
        }
    }

    fn check_cancelled(&self) -> Result<(), Error> {
        if self.cancel.load(Ordering::SeqCst) {
            Err(Error::Cancelled)
        } else {
            Ok(())
        }
    }

    /// Stops a download or load in progress and frees the model's memory.
    pub fn cancel_and_unload(&self) {
        self.cancel.store(true, Ordering::SeqCst);
        self.runtime.unload();
        self.set_state(ModelState::Disabled);
    }

    pub fn remove_model(&self) -> Result<(), Error> {
        self.cancel_and_unload();
        let _ = fs::remove_file(part_path(&self.model_path));
        if self.model_exists() {
            fs::remove_file(&self.model_path).map_err(Error::failed)?;
        }
        self.set_state(ModelState::Unavailable);
        Ok(())
    }

    fn download(&self) -> Result<(), Error> {
        self.set_state(ModelState::Downloading(0.0));
        if let Some(directory) = self.model_path.parent() {
            fs::create_dir_all(directory).map_err(Error::failed)?;
        }
        let partial = part_path(&self.model_path);
        let _ = fs::remove_file(&partial);
        let mut response = crate::runtime::http_agent(None)
            .get(&self.source_url)
            .call()
            .map_err(|error| Error::failed(format!("model download failed: {error}")))?;
        if response.status() != 200 {
            return Err(Error::failed(format!("model download failed: HTTP {}", response.status())));
        }
        let total = response.body().content_length();
        let mut reader = response.body_mut().with_config().limit(u64::MAX).reader();
        let mut file = File::create(&partial).map_err(Error::failed)?;
        let mut hash = Sha256::new();
        let mut buffer = vec![0u8; 1 << 20];
        let (mut written, mut reported) = (0u64, 0.0);
        loop {
            self.check_cancelled()?;
            let count = reader.read(&mut buffer).map_err(|error| Error::failed(format!("model download failed: {error}")))?;
            if count == 0 {
                break;
            }
            file.write_all(&buffer[..count]).map_err(Error::failed)?;
            hash.update(&buffer[..count]);
            written += count as u64;
            if let Some(total) = total.filter(|&t| t > 0) {
                let progress = written as f64 / total as f64;
                if progress - reported >= 0.01 {
                    reported = progress;
                    self.set_state(ModelState::Downloading(progress));
                }
            }
        }
        drop(file);
        self.set_state(ModelState::Verifying);
        if hex(&hash.finalize()) != self.expected_sha256 {
            let _ = fs::remove_file(&partial);
            return Err(Error::failed("The model checksum did not match. Download it again."));
        }
        let _ = fs::remove_file(&self.model_path);
        fs::rename(&partial, &self.model_path).map_err(Error::failed)
    }

    /// Restarts a runtime that stopped after loading (for example, a crashed
    /// llama-server) and retries once.
    fn with_runtime<T>(&self, body: impl Fn(&dyn Runtime) -> Result<T, Error>) -> Result<T, Error> {
        if !self.is_ready() {
            return Err(Error::failed("The model is not ready."));
        }
        if !self.runtime.is_ready() {
            self.restart()?;
        }
        match body(&*self.runtime) {
            Err(Error::Failed(_)) if !self.runtime.is_ready() && self.is_ready() => {
                self.restart()?;
                body(&*self.runtime)
            }
            result => result,
        }
    }

    fn restart(&self) -> Result<(), Error> {
        let _guard = self.restart.lock().unwrap();
        if self.runtime.is_ready() {
            return Ok(());
        }
        self.runtime.load(&self.model_path)?;
        if !self.is_ready() {
            self.runtime.unload();
            return Err(Error::failed("The model is not ready."));
        }
        Ok(())
    }
}

impl Model for ModelManager {
    fn generate(&self, system: &str, prompt: &str) -> Result<String, Error> {
        self.with_runtime(|runtime| runtime.generate(system, prompt))
    }

    fn yes_probability(&self, system: &str, prompt: &str, answer: &str, question: &str) -> Result<f64, Error> {
        self.with_runtime(|runtime| runtime.yes_probability(system, prompt, answer, question))
    }
}

fn part_path(path: &Path) -> PathBuf {
    let mut name = path.as_os_str().to_owned();
    name.push(".part");
    PathBuf::from(name)
}

pub fn sha256(path: &Path) -> Result<String, Error> {
    let mut file = File::open(path).map_err(Error::failed)?;
    let mut hash = Sha256::new();
    let mut buffer = vec![0u8; 4 << 20];
    loop {
        let count = file.read(&mut buffer).map_err(Error::failed)?;
        if count == 0 {
            return Ok(hex(&hash.finalize()));
        }
        hash.update(&buffer[..count]);
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::sync::atomic::AtomicUsize;

    #[derive(Default)]
    struct FakeRuntime {
        ready: AtomicBool,
        loads: AtomicUsize,
        crash_next: AtomicBool,
    }

    impl Runtime for Arc<FakeRuntime> {
        fn is_ready(&self) -> bool {
            self.ready.load(Ordering::SeqCst)
        }
        fn load(&self, model: &Path) -> Result<(), Error> {
            assert!(model.ends_with(MODEL_FILE_NAME));
            self.loads.fetch_add(1, Ordering::SeqCst);
            self.ready.store(true, Ordering::SeqCst);
            Ok(())
        }
        fn generate(&self, _: &str, _: &str) -> Result<String, Error> {
            if self.crash_next.swap(false, Ordering::SeqCst) {
                self.ready.store(false, Ordering::SeqCst);
                return Err(Error::failed("connection refused"));
            }
            Ok("ok".into())
        }
        fn yes_probability(&self, _: &str, _: &str, _: &str, _: &str) -> Result<f64, Error> {
            Ok(1.0)
        }
        fn unload(&self) {
            self.ready.store(false, Ordering::SeqCst);
        }
    }

    /// Serves `body` once over HTTP.
    fn serve(body: &'static [u8]) -> String {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = [0u8; 4096];
            let _ = stream.read(&mut request);
            let header = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
            stream.write_all(header.as_bytes()).unwrap();
            stream.write_all(body).unwrap();
        });
        format!("http://{address}/model.gguf")
    }

    fn directory(name: &str) -> PathBuf {
        let path = std::env::temp_dir().join(format!("grammar-model-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        path
    }

    const HELLO_SHA256: &str = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";

    #[test]
    fn downloads_verifies_and_loads() {
        let runtime = Arc::new(FakeRuntime::default());
        let directory = directory("download");
        let manager = ModelManager::with_source(Box::new(runtime.clone()), &directory, serve(b"hello"), HELLO_SHA256);
        manager.prepare(false);
        assert_eq!(manager.state(), ModelState::Ready);
        assert_eq!(fs::read(directory.join(MODEL_FILE_NAME)).unwrap(), b"hello");
        assert_eq!(manager.generate("s", "p").unwrap(), "ok");
    }

    #[test]
    fn rejects_a_checksum_mismatch() {
        let runtime = Arc::new(FakeRuntime::default());
        let directory = directory("mismatch");
        let manager = ModelManager::with_source(Box::new(runtime.clone()), &directory, serve(b"tampered"), HELLO_SHA256);
        manager.prepare(false);
        assert!(matches!(manager.state(), ModelState::Failed(m) if m.contains("checksum")));
        assert!(!manager.model_exists());
        assert_eq!(runtime.loads.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn restarts_a_crashed_runtime_and_unloads() {
        let runtime = Arc::new(FakeRuntime::default());
        let manager = ModelManager::scripted(Box::new(runtime.clone()), Box::new(|_| {}));
        manager.prepare(false);
        runtime.crash_next.store(true, Ordering::SeqCst);
        assert_eq!(manager.generate("s", "p").unwrap(), "ok");
        assert_eq!(runtime.loads.load(Ordering::SeqCst), 2);
        manager.cancel_and_unload();
        assert_eq!(manager.state(), ModelState::Disabled);
        assert!(!runtime.is_ready());
        assert!(manager.generate("s", "p").is_err());
    }
}
