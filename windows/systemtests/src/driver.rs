use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::time::{Duration, Instant};

use serde_json::{json, Value};
use windows::core::{BOOL, PCWSTR};
use windows::Win32::Foundation::{HWND, LPARAM, RECT, WPARAM};
use windows::Win32::UI::HiDpi::{SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::*;

type Result<T = ()> = std::result::Result<T, String>;

const TEXT: &str = "Teh dogs go home due to the fact that it rained.";

fn rules() -> Value {
    let edit = |source: &str, replacement: &str, category: &str, rationale: &str| {
        json!({"source": source, "replacement": replacement, "category": category, "confidence": 0.99, "rationale": rationale})
    };
    json!({"rules": [
        {"pass": "grammar", "contains": "dogs go", "edits": [edit("go", "goes", "grammar", "Subject-verb agreement")]},
        {"pass": "style", "contains": "due to the fact that",
         "edits": [edit("due to the fact that", "because", "style", "More concise")]},
    ]})
}

struct Session {
    app: Child,
    notepad: Child,
    state: PathBuf,
    window: HWND,
}

impl Drop for Session {
    fn drop(&mut self) {
        let _ = self.notepad.kill();
        let _ = self.app.kill();
    }
}

fn state(path: &Path) -> Value {
    std::fs::read(path).ok().and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or(Value::Null)
}

fn wait_for<T>(what: &str, timeout: Duration, mut check: impl FnMut() -> Option<T>) -> Result<T> {
    let deadline = Instant::now() + timeout;
    loop {
        if let Some(value) = check() {
            return Ok(value);
        }
        if Instant::now() > deadline {
            return Err(format!("timed out waiting for {what}"));
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

fn underlines(state: &Value) -> Vec<(String, String, (f64, f64))> {
    state["underlines"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|u| {
            let center = (
                u["x"].as_f64().unwrap_or(0.0) + u["width"].as_f64().unwrap_or(0.0) / 2.0,
                u["y"].as_f64().unwrap_or(0.0) + u["height"].as_f64().unwrap_or(0.0) / 2.0,
            );
            (u["source"].as_str().unwrap_or("").to_owned(), u["category"].as_str().unwrap_or("").to_owned(), center)
        })
        .collect()
}

fn center(rect: &Value) -> (f64, f64) {
    (
        rect["x"].as_f64().unwrap_or(0.0) + rect["width"].as_f64().unwrap_or(0.0) / 2.0,
        rect["y"].as_f64().unwrap_or(0.0) + rect["height"].as_f64().unwrap_or(0.0) / 2.0,
    )
}

fn send(inputs: &[INPUT]) {
    unsafe { SendInput(inputs, std::mem::size_of::<INPUT>() as i32) };
}

fn mouse(flags: MOUSE_EVENT_FLAGS, x: i32, y: i32) -> INPUT {
    INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 { mi: MOUSEINPUT { dx: x, dy: y, mouseData: 0, dwFlags: flags, time: 0, dwExtraInfo: 0 } },
    }
}

fn move_mouse(x: f64, y: f64) {
    unsafe {
        let (left, top) = (GetSystemMetrics(SM_XVIRTUALSCREEN), GetSystemMetrics(SM_YVIRTUALSCREEN));
        let (width, height) = (GetSystemMetrics(SM_CXVIRTUALSCREEN), GetSystemMetrics(SM_CYVIRTUALSCREEN));
        let nx = ((x - left as f64) * 65535.0 / (width - 1).max(1) as f64).round() as i32;
        let ny = ((y - top as f64) * 65535.0 / (height - 1).max(1) as f64).round() as i32;
        send(&[mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK, nx, ny)]);
    }
}

fn click(x: f64, y: f64) {
    move_mouse(x, y);
    std::thread::sleep(Duration::from_millis(150));
    send(&[mouse(MOUSEEVENTF_LEFTDOWN, 0, 0)]);
    std::thread::sleep(Duration::from_millis(60));
    send(&[mouse(MOUSEEVENTF_LEFTUP, 0, 0)]);
    std::thread::sleep(Duration::from_millis(200));
}

fn type_text(text: &str) {
    for unit in text.encode_utf16() {
        let key = |flags| INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT { wVk: VIRTUAL_KEY(0), wScan: unit, dwFlags: flags, time: 0, dwExtraInfo: 0 },
            },
        };
        send(&[key(KEYEVENTF_UNICODE), key(KEYEVENTF_UNICODE | KEYEVENTF_KEYUP)]);
        std::thread::sleep(Duration::from_millis(15));
    }
}

fn notepad_window(process_id: u32) -> Option<HWND> {
    struct Search(u32, Option<HWND>);
    unsafe extern "system" fn visit(window: HWND, data: LPARAM) -> BOOL {
        let search = &mut *(data.0 as *mut Search);
        let mut owner = 0;
        GetWindowThreadProcessId(window, Some(&mut owner));
        if owner == search.0 && IsWindowVisible(window).as_bool() {
            search.1 = Some(window);
            return false.into();
        }
        true.into()
    }
    let mut search = Search(process_id, None);
    let _ = unsafe { EnumWindows(Some(visit), LPARAM(&mut search as *mut _ as isize)) };
    search.1
}

/// The text of Notepad's edit control.
fn notepad_text(window: HWND) -> String {
    unsafe {
        let mut edit = HWND::default();
        for class in ["Edit", "RichEditD2DPT"] {
            let class: Vec<u16> = class.encode_utf16().chain(Some(0)).collect();
            if let Ok(found) = FindWindowExW(Some(window), None, PCWSTR(class.as_ptr()), PCWSTR::null()) {
                edit = found;
                break;
            }
        }
        if edit.is_invalid() {
            return String::new();
        }
        let length = SendMessageW(edit, WM_GETTEXTLENGTH, None, None).0 as usize;
        let mut buffer = vec![0u16; length + 1];
        let copied = SendMessageW(edit, WM_GETTEXT, Some(WPARAM(buffer.len())), Some(LPARAM(buffer.as_mut_ptr() as isize))).0;
        String::from_utf16_lossy(&buffer[..copied as usize])
    }
}

fn start(app: &Path, work: &Path) -> Result<Session> {
    let _ = std::fs::remove_dir_all(work);
    std::fs::create_dir_all(work.join("appdata")).map_err(|e| e.to_string())?;
    let script = work.join("script.json");
    std::fs::write(&script, rules().to_string()).map_err(|e| e.to_string())?;
    let state_path = work.join("state.json");
    let app = Command::new(app)
        .env("GRAMMAR_CHECKER_SCRIPT", &script)
        .env("GRAMMAR_CHECKER_SCRIPT_LOG", work.join("requests.log"))
        .env("GRAMMAR_CHECKER_STATE_FILE", &state_path)
        .env("LOCALAPPDATA", work.join("appdata"))
        .spawn()
        .map_err(|e| format!("could not launch the app: {e}"))?;
    let notepad = Command::new("notepad.exe").spawn().map_err(|e| format!("could not launch Notepad: {e}"))?;
    let notepad_id = notepad.id();
    let mut session = Session { app, notepad, state: state_path, window: HWND::default() };
    session.window = wait_for("Notepad's window", Duration::from_secs(20), || notepad_window(notepad_id))?;
    wait_for("the scripted model", Duration::from_secs(30), || {
        let state = state(&session.state);
        (state["enabled"] == true && state["modelState"] == "Ready").then_some(())
    })?;
    Ok(session)
}

impl Session {
    /// Clicks into Notepad's text area so it has keyboard focus.
    fn focus_notepad(&self) {
        let mut rect = RECT::default();
        let _ = unsafe { GetWindowRect(self.window, &mut rect) };
        click((rect.left + rect.right) as f64 / 2.0, (rect.top + rect.bottom) as f64 / 2.0);
    }

    fn underline(&self, source: &str) -> Result<(f64, f64)> {
        wait_for(&format!("an underline under {source:?}"), Duration::from_secs(20), || {
            underlines(&state(&self.state)).into_iter().find(|(s, _, _)| s == source).map(|(_, _, c)| c)
        })
    }

    fn open_card(&self, source: &str) -> Result<Value> {
        let (x, y) = self.underline(source)?;
        click(x, y);
        wait_for(&format!("the card for {source:?}"), Duration::from_secs(5), || {
            let card = state(&self.state)["card"].clone();
            (card["source"] == source).then_some(card)
        })
    }
}

fn shows_corrections_and_style(session: &Session) -> Result {
    session.focus_notepad();
    type_text(TEXT);
    wait_for("Notepad to receive the typed text", Duration::from_secs(5), || {
        (notepad_text(session.window) == TEXT).then_some(())
    })
    .map_err(|e| format!("{e}; Notepad has {:?}", notepad_text(session.window)))?;
    let grammar = session.underline("go")?;
    session.underline("due to the fact that")?;
    let all = underlines(&state(&session.state));
    let categories: Vec<_> = all.iter().map(|(s, c, _)| format!("{s}={c}")).collect();
    println!("  underlines: {}", categories.join(", "));
    if !all.iter().any(|(s, c, _)| s == "Teh" && c == "spelling") {
        return Err(format!("the Windows dictionary did not flag \"Teh\": {categories:?}"));
    }
    if grammar.1 <= 0.0 {
        return Err("the grammar underline has no screen position".into());
    }
    Ok(())
}

fn accept_replaces_the_text(session: &Session) -> Result {
    let card = session.open_card("go")?;
    let (x, y) = center(&card["accept"]);
    click(x, y);
    let expected = TEXT.replace("dogs go", "dogs goes");
    wait_for("Notepad to show the accepted text", Duration::from_secs(5), || {
        (notepad_text(session.window) == expected).then_some(())
    })
    .map_err(|e| format!("{e}; Notepad has {:?}", notepad_text(session.window)))?;
    wait_for("the accepted underline to go away", Duration::from_secs(5), || {
        (!underlines(&state(&session.state)).iter().any(|(s, _, _)| s == "go")).then_some(())
    })
}

fn dismiss_hides_the_suggestion(session: &Session) -> Result {
    let card = session.open_card("due to the fact that")?;
    let (x, y) = center(&card["dismiss"]);
    click(x, y);
    let gone = || !underlines(&state(&session.state)).iter().any(|(s, _, _)| s == "due to the fact that");
    wait_for("the dismissed underline to go away", Duration::from_secs(5), || gone().then_some(()))?;
    std::thread::sleep(Duration::from_secs(3));
    if !gone() {
        return Err("the dismissed suggestion came back".into());
    }
    if notepad_text(session.window).contains("because") {
        return Err("dismissing changed the text".into());
    }
    Ok(())
}

pub fn run() -> i32 {
    unsafe {
        let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    }
    let arguments: Vec<String> = std::env::args().collect();
    let value = |name: &str| arguments.iter().position(|a| a == name).and_then(|i| arguments.get(i + 1)).cloned();
    let (Some(app), Some(work)) = (value("--app"), value("--work")) else {
        eprintln!("usage: grammar-checker-system-tests --app GrammarChecker.exe --work DIR");
        return 2;
    };
    let session = match start(Path::new(&app), Path::new(&work)) {
        Ok(session) => session,
        Err(error) => {
            eprintln!("setup failed: {error}");
            return 1;
        }
    };
    type Test = fn(&Session) -> Result;
    let tests: [(&str, Test); 3] = [
        ("shows_corrections_and_style", shows_corrections_and_style),
        ("accept_replaces_the_text", accept_replaces_the_text),
        ("dismiss_hides_the_suggestion", dismiss_hides_the_suggestion),
    ];
    let mut failures = 0;
    for (name, test) in tests {
        match test(&session) {
            Ok(()) => println!("PASS {name}"),
            Err(error) => {
                failures += 1;
                println!("FAIL {name}: {error}");
            }
        }
    }
    drop(session);
    println!("{} passed, {failures} failed", tests.len() - failures);
    i32::from(failures > 0)
}
