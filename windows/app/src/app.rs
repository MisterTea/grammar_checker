//! The UI thread: a hidden window that owns the tray icon and the overlay,
//! the model's lifecycle, and the coordinator thread.
//!
//! System tests drive the real app with the same hooks as the macOS app:
//! - `GRAMMAR_CHECKER_SCRIPT`: a `ScriptedRuntime` script replaces llama.cpp.
//! - `GRAMMAR_CHECKER_SCRIPT_LOG`: receives one line per model request.
//! - `GRAMMAR_CHECKER_STATE_FILE`: receives the overlay and app state.

use std::cell::RefCell;
use std::fs::OpenOptions;
use std::io::Write;
use std::path::PathBuf;
use std::sync::mpsc::{self, Sender};
use std::sync::{Arc, Mutex};

use grammar_core::coordinator::{Command, Coordinator, EngineChecker, Overlay as CoreOverlay, Timing};
use grammar_core::engine::Engine;
use grammar_core::model::{ModelManager, ModelState};
use grammar_core::runtime::{LlamaServer, Runtime};
use grammar_core::scripted::ScriptedRuntime;
use grammar_core::settings::SettingsStore;
use grammar_core::state::{RecordingOverlay, StateFile};
use grammar_core::suggestion::{Rect, Suggestion};
use windows::core::{w, HSTRING, PCWSTR};
use windows::Win32::Foundation::{HWND, LPARAM, LRESULT, POINT, WPARAM};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Shell::{
    Shell_NotifyIconW, NIF_ICON, NIF_MESSAGE, NIF_TIP, NIM_ADD, NIM_DELETE, NIM_MODIFY, NOTIFYICONDATAW,
};
use windows::Win32::UI::WindowsAndMessaging::*;

use crate::overlay::{self, CardAction, Overlay};
use crate::system;

const WM_APP_OVERLAY: u32 = WM_APP + 1;
const WM_APP_MODEL: u32 = WM_APP + 2;
const WM_APP_TRAY: u32 = WM_APP + 3;

const LLAMA_PORT: u16 = 39_281;

mod menu_id {
    pub const TOGGLE: usize = 1;
    pub const LOGIN: usize = 2;
    pub const DOWNLOAD: usize = 3;
    pub const CANCEL_DOWNLOAD: usize = 4;
    pub const REMOVE_MODEL: usize = 5;
    pub const QUIT: usize = 6;
    pub const TURN_OFF_HERE: usize = 7;
    pub const TURN_ON_APP: usize = 1_000;
}

struct App {
    window: HWND,
    overlay: Overlay,
    commands: Sender<Command>,
    manager: Arc<ModelManager>,
    settings: Arc<Mutex<SettingsStore>>,
    state_file: Option<Arc<StateFile>>,
    prepare_lock: Arc<Mutex<()>>,
    icon: HICON,
    taskbar_created: u32,
    /// The app whose text the open card belongs to.
    card_app: Option<system::ForegroundApp>,
}

thread_local! {
    static APP: RefCell<Option<App>> = const { RefCell::new(None) };
}

/// Runs `body` with the app. Never call anything that pumps messages (menus,
/// message boxes) inside it.
fn with_app<T>(body: impl FnOnce(&mut App) -> T) -> Option<T> {
    APP.with(|app| app.try_borrow_mut().ok().and_then(|mut app| app.as_mut().map(body)))
}

struct OverlayProxy(isize);

impl OverlayProxy {
    fn post(&self, update: Option<Vec<(Suggestion, Rect)>>) {
        let update = Box::into_raw(Box::new(update));
        let posted = unsafe { PostMessageW(Some(HWND(self.0 as *mut _)), WM_APP_OVERLAY, WPARAM(0), LPARAM(update as isize)) };
        if posted.is_err() {
            drop(unsafe { Box::from_raw(update) });
        }
    }
}

impl CoreOverlay for OverlayProxy {
    fn show(&mut self, suggestions: &[(Suggestion, Rect)]) {
        self.post(Some(suggestions.to_vec()));
    }

    fn clear(&mut self) {
        self.post(None);
    }
}

struct FileLogger(Mutex<Option<std::fs::File>>);

impl log::Log for FileLogger {
    fn enabled(&self, metadata: &log::Metadata) -> bool {
        metadata.level() <= log::Level::Info
    }

    fn log(&self, record: &log::Record) {
        let ours = record.target().starts_with("grammar_core") || record.target().starts_with("GrammarChecker");
        if !self.enabled(record.metadata()) || !ours {
            return;
        }
        if let Some(file) = self.0.lock().unwrap().as_mut() {
            let seconds = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_secs();
            let _ = writeln!(file, "{seconds} {} {}", record.level(), record.args());
        }
    }

    fn flush(&self) {}
}

fn init_logging(directory: &std::path::Path) {
    let file = OpenOptions::new().create(true).append(true).open(directory.join("GrammarChecker.log")).ok();
    let logger = Box::leak(Box::new(FileLogger(Mutex::new(file))));
    if log::set_logger(logger).is_ok() {
        log::set_max_level(log::LevelFilter::Info);
    }
}

pub fn run() {
    system::enable_dpi_awareness();
    if !system::acquire_single_instance("Local\\GrammarChecker.SingleInstance") {
        return;
    }
    system::kill_children_on_exit();
    let directory = system::data_directory();
    let _ = std::fs::create_dir_all(&directory);
    init_logging(&directory);

    let script = std::env::var_os("GRAMMAR_CHECKER_SCRIPT").map(PathBuf::from);
    let script_log = std::env::var_os("GRAMMAR_CHECKER_SCRIPT_LOG").map(PathBuf::from);
    let state_path = std::env::var_os("GRAMMAR_CHECKER_STATE_FILE").map(PathBuf::from);
    let testing = script.is_some() || state_path.is_some();
    let state_file = state_path.map(StateFile::new);
    let settings = Arc::new(Mutex::new(if testing {
        SettingsStore::in_memory()
    } else {
        SettingsStore::open(&directory.join("settings.json"))
    }));

    let window = create_window();
    let window_id = window.0 as isize;
    let on_change: Box<dyn Fn(&ModelState) + Send + Sync> = {
        let state_file = state_file.clone();
        Box::new(move |state| {
            if let Some(file) = &state_file {
                file.set_model_state(state.description());
            }
            let _ = unsafe { PostMessageW(Some(HWND(window_id as *mut _)), WM_APP_MODEL, WPARAM(0), LPARAM(0)) };
        })
    };
    let manager = match &script {
        Some(script) => ModelManager::scripted(Box::new(ScriptedRuntime::new(script.clone(), script_log)), on_change),
        None => {
            let server: Box<dyn Runtime> = Box::new(LlamaServer::new(system::llama_server_path(), LLAMA_PORT));
            ModelManager::new(server, &directory, on_change)
        }
    };

    let (commands, receiver) = mpsc::channel();
    {
        let (manager, settings, state_file, commands) = (manager.clone(), settings.clone(), state_file.clone(), commands.clone());
        std::thread::spawn(move || {
            system::ensure_com();
            let desktop = match crate::uia::UiaDesktop::new() {
                Ok(desktop) => desktop,
                Err(error) => {
                    log::error!("UI Automation is unavailable: {error}");
                    return;
                }
            };
            let spell: Arc<dyn grammar_core::engine::SpellChecker> = Arc::new(crate::spell::WindowsSpellChecker::new());
            let ready = manager.clone();
            let checker = Arc::new(EngineChecker::new(
                Engine::new(manager, spell.clone()),
                spell,
                Box::new(move || ready.is_ready()),
            ));
            let is_disabled = Box::new(move |app: &str| settings.lock().unwrap().is_disabled(app));
            let overlay = OverlayProxy(window_id);
            match state_file {
                Some(file) => Coordinator::new(desktop, RecordingOverlay { inner: overlay, file }, checker, is_disabled, commands, Timing::default())
                    .run(receiver),
                None => Coordinator::new(desktop, overlay, checker, is_disabled, commands, Timing::default()).run(receiver),
            }
        });
    }

    let app = App {
        window,
        overlay: Overlay::new(window, state_file.clone()),
        commands,
        manager,
        settings,
        state_file,
        prepare_lock: Arc::new(Mutex::new(())),
        icon: make_icon(unsafe { GetSystemMetrics(SM_CXSMICON) }.max(16)),
        taskbar_created: unsafe { RegisterWindowMessageW(w!("TaskbarCreated")) },
        card_app: None,
    };
    APP.with(|cell| *cell.borrow_mut() = Some(app));
    with_app(|app| {
        app.add_tray_icon();
        if !testing {
            app.configure_launch_at_login_once();
        }
        let enabled = app.settings.lock().unwrap().get().checking_enabled;
        app.set_enabled(enabled);
    });

    let mut message = MSG::default();
    while unsafe { GetMessageW(&mut message, None, 0, 0) }.as_bool() {
        unsafe {
            let _ = TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }

    let taken = APP.with(|cell| cell.borrow_mut().take());
    if let Some(app) = taken {
        let _ = app.commands.send(Command::Quit);
        app.manager.cancel_and_unload();
        app.remove_tray_icon();
    }
}

fn create_window() -> HWND {
    unsafe {
        let instance = GetModuleHandleW(None).unwrap_or_default().into();
        let class = WNDCLASSW {
            lpfnWndProc: Some(window_procedure),
            hInstance: instance,
            lpszClassName: w!("GrammarCheckerApp"),
            ..Default::default()
        };
        RegisterClassW(&class);
        CreateWindowExW(
            WS_EX_TOOLWINDOW,
            w!("GrammarCheckerApp"),
            w!("GrammarChecker"),
            WS_OVERLAPPED,
            0,
            0,
            0,
            0,
            None,
            None,
            Some(instance),
            None,
        )
        .expect("create the app window")
    }
}

impl App {
    fn tray_data(&self) -> NOTIFYICONDATAW {
        let mut data = NOTIFYICONDATAW {
            cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: self.window,
            uID: 1,
            uFlags: NIF_ICON | NIF_MESSAGE | NIF_TIP,
            uCallbackMessage: WM_APP_TRAY,
            hIcon: self.icon,
            ..Default::default()
        };
        let enabled = self.settings.lock().unwrap().get().checking_enabled;
        let status = if enabled { self.manager.state().description() } else { "Off".to_owned() };
        let tip: Vec<u16> = format!("GrammarChecker — {status}").encode_utf16().take(127).collect();
        data.szTip[..tip.len()].copy_from_slice(&tip);
        data
    }

    fn add_tray_icon(&self) {
        let _ = unsafe { Shell_NotifyIconW(NIM_ADD, &self.tray_data()) };
    }

    fn update_tray_icon(&self) {
        let _ = unsafe { Shell_NotifyIconW(NIM_MODIFY, &self.tray_data()) };
    }

    fn remove_tray_icon(&self) {
        let _ = unsafe { Shell_NotifyIconW(NIM_DELETE, &self.tray_data()) };
    }

    fn configure_launch_at_login_once(&self) {
        let mut settings = self.settings.lock().unwrap();
        if settings.get().did_configure_launch_at_login {
            return;
        }
        if let Err(error) = system::set_launch_at_login(true) {
            log::warn!("could not register launch at login: {error}");
        }
        settings.update(|s| s.did_configure_launch_at_login = true);
    }

    fn set_enabled(&mut self, enabled: bool) {
        self.settings.lock().unwrap().update(|s| s.checking_enabled = enabled);
        let _ = self.commands.send(Command::SetRunning(enabled));
        if let Some(file) = &self.state_file {
            file.set_enabled(enabled);
        }
        if enabled {
            self.prepare(false);
        } else {
            self.overlay.clear();
            self.manager.cancel_and_unload();
        }
        self.update_tray_icon();
    }

    /// Downloads and loads the model on a background thread.
    fn prepare(&self, force_download: bool) {
        let (manager, lock, settings) = (self.manager.clone(), self.prepare_lock.clone(), self.settings.clone());
        std::thread::spawn(move || {
            let _guard = lock.lock().unwrap();
            let enabled = settings.lock().unwrap().get().checking_enabled;
            if enabled && (force_download || !manager.is_ready()) {
                manager.prepare(force_download);
            }
        });
    }

    fn tray_menu(&self) -> HMENU {
        unsafe {
            let menu = CreatePopupMenu().unwrap_or_default();
            let settings = self.settings.lock().unwrap();
            let enabled = settings.get().checking_enabled;
            let state = self.manager.state();
            let status = if enabled { state.description() } else { "GrammarChecker is off".to_owned() };
            append(menu, MF_STRING | MF_GRAYED, 0, &status);
            append(menu, MF_STRING, menu_id::TOGGLE, if enabled { "Turn GrammarChecker Off" } else { "Turn GrammarChecker On" });
            let login = if system::launch_at_login_enabled() { MF_CHECKED } else { MF_UNCHECKED };
            append(menu, MF_STRING | login, menu_id::LOGIN, "Launch at Login");
            append(menu, MF_SEPARATOR, 0, "");
            match state {
                ModelState::Downloading(_) => append(menu, MF_STRING, menu_id::CANCEL_DOWNLOAD, "Cancel Download"),
                ModelState::Unavailable | ModelState::Failed(_) if enabled => {
                    append(menu, MF_STRING, menu_id::DOWNLOAD, "Download / Retry Model")
                }
                _ => {}
            }
            if !settings.get().disabled_apps.is_empty() {
                let submenu = CreatePopupMenu().unwrap_or_default();
                for (index, name) in settings.get().disabled_apps.values().enumerate() {
                    append(submenu, MF_STRING, menu_id::TURN_ON_APP + index, &format!("Turn On in {name}"));
                }
                let _ = AppendMenuW(menu, MF_POPUP, submenu.0 as usize, &HSTRING::from("Turned Off In"));
            }
            if self.manager.model_exists() {
                append(menu, MF_STRING, menu_id::REMOVE_MODEL, "Remove Downloaded Model…");
            }
            append(menu, MF_SEPARATOR, 0, "");
            append(menu, MF_STRING, menu_id::QUIT, "Quit GrammarChecker");
            menu
        }
    }

    /// The menu behind the suggestion card's gear button.
    fn card_menu(&self) -> HMENU {
        unsafe {
            let menu = CreatePopupMenu().unwrap_or_default();
            if let Some(target) = &self.card_app {
                append(menu, MF_STRING, menu_id::TURN_OFF_HERE, &format!("Turn Off in {}", target.name));
            }
            let settings = self.settings.lock().unwrap();
            if !settings.get().disabled_apps.is_empty() {
                append(menu, MF_SEPARATOR, 0, "");
                append(menu, MF_STRING | MF_GRAYED, 0, "Turned Off In");
                for (index, name) in settings.get().disabled_apps.values().enumerate() {
                    append(menu, MF_STRING, menu_id::TURN_ON_APP + index, name);
                }
            }
            menu
        }
    }
}

fn append(menu: HMENU, flags: MENU_ITEM_FLAGS, id: usize, title: &str) {
    let title = HSTRING::from(title);
    let pointer = if flags.contains(MF_SEPARATOR) { PCWSTR::null() } else { PCWSTR(title.as_ptr()) };
    let _ = unsafe { AppendMenuW(menu, flags, id, pointer) };
}

/// Shows `menu` at `point` and returns the chosen command. The owner must
/// be foreground for the menu to close normally; focus goes back after.
fn track(window: HWND, menu: HMENU, point: POINT, restore: Option<HWND>) -> usize {
    unsafe {
        let _ = SetForegroundWindow(window);
        let chosen = TrackPopupMenu(
            menu,
            TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
            point.x,
            point.y,
            None,
            window,
            None,
        );
        let _ = PostMessageW(Some(window), WM_NULL, WPARAM(0), LPARAM(0));
        let _ = DestroyMenu(menu);
        if let Some(previous) = restore {
            let _ = SetForegroundWindow(previous);
        }
        chosen.0 as usize
    }
}

fn handle_menu_command(id: usize) {
    match id {
        menu_id::TOGGLE => {
            with_app(|app| {
                let enabled = app.settings.lock().unwrap().get().checking_enabled;
                app.set_enabled(!enabled);
            });
        }
        menu_id::LOGIN => {
            let result = system::set_launch_at_login(!system::launch_at_login_enabled());
            if let Err(message) = result {
                message_box("Could Not Change Login Item", &message, MB_OK | MB_ICONWARNING);
            }
        }
        menu_id::DOWNLOAD => {
            with_app(|app| app.prepare(true));
        }
        menu_id::CANCEL_DOWNLOAD => {
            with_app(|app| app.manager.cancel_and_unload());
        }
        menu_id::REMOVE_MODEL => {
            let confirmed = message_box(
                "Remove the downloaded model?",
                "GrammarChecker will download it again the next time checking is turned on.",
                MB_OKCANCEL | MB_ICONQUESTION,
            ) == IDOK;
            if confirmed {
                with_app(|app| {
                    let (manager, lock, settings, window) =
                        (app.manager.clone(), app.prepare_lock.clone(), app.settings.clone(), app.window.0 as isize);
                    std::thread::spawn(move || {
                        let _guard = lock.lock().unwrap();
                        if let Err(error) = manager.remove_model() {
                            log::error!("could not remove the model: {error}");
                        }
                        if settings.lock().unwrap().get().checking_enabled {
                            manager.prepare(false);
                        }
                        let _ = unsafe { PostMessageW(Some(HWND(window as *mut _)), WM_APP_MODEL, WPARAM(0), LPARAM(0)) };
                    });
                });
            }
        }
        menu_id::QUIT => {
            with_app(|app| unsafe {
                let _ = DestroyWindow(app.window);
            });
        }
        menu_id::TURN_OFF_HERE => {
            with_app(|app| {
                if let Some(target) = app.card_app.take() {
                    app.settings.lock().unwrap().disable(&target.exe, &target.name);
                    app.overlay.clear();
                    let _ = app.commands.send(Command::Refresh);
                }
            });
        }
        id if id >= menu_id::TURN_ON_APP => {
            with_app(|app| {
                let mut settings = app.settings.lock().unwrap();
                let exe = settings.get().disabled_apps.keys().nth(id - menu_id::TURN_ON_APP).cloned();
                if let Some(exe) = exe {
                    settings.enable(&exe);
                }
                drop(settings);
                let _ = app.commands.send(Command::Refresh);
            });
        }
        _ => {}
    }
}

fn message_box(title: &str, message: &str, style: MESSAGEBOX_STYLE) -> MESSAGEBOX_RESULT {
    let window = with_app(|app| app.window).unwrap_or_default();
    unsafe {
        let _ = SetForegroundWindow(window);
        MessageBoxW(Some(window), &HSTRING::from(message), &HSTRING::from(title), style | MB_SETFOREGROUND)
    }
}

unsafe extern "system" fn window_procedure(window: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    match message {
        WM_APP_OVERLAY => {
            let update = *Box::from_raw(lparam.0 as *mut Option<Vec<(Suggestion, Rect)>>);
            with_app(|app| match update {
                Some(suggestions) => app.overlay.show(suggestions),
                None => app.overlay.clear(),
            });
            LRESULT(0)
        }
        WM_APP_MODEL => {
            with_app(|app| app.update_tray_icon());
            LRESULT(0)
        }
        WM_APP_TRAY => {
            let event = (lparam.0 as u32) & 0xFFFF;
            if event == WM_RBUTTONUP || event == WM_LBUTTONUP || event == WM_CONTEXTMENU {
                if let Some(menu) = with_app(|app| app.tray_menu()) {
                    let mut point = POINT::default();
                    let _ = GetCursorPos(&mut point);
                    handle_menu_command(track(window, menu, point, None));
                }
            }
            LRESULT(0)
        }
        overlay::WM_APP_POINTER_MOVED => {
            let (x, y) = overlay::unpack_point(lparam);
            with_app(|app| app.overlay.pointer_moved(x, y));
            LRESULT(0)
        }
        overlay::WM_APP_POINTER_DOWN => {
            let (x, y) = overlay::unpack_point(lparam);
            with_app(|app| app.overlay.pointer_down(x, y));
            LRESULT(0)
        }
        WM_TIMER => {
            with_app(|app| app.overlay.timer(wparam.0));
            LRESULT(0)
        }
        WM_DESTROY => {
            PostQuitMessage(0);
            LRESULT(0)
        }
        _ => {
            let taskbar_created = with_app(|app| app.taskbar_created).unwrap_or(u32::MAX);
            if message == taskbar_created {
                with_app(|app| app.add_tray_icon());
                return LRESULT(0);
            }
            DefWindowProcW(window, message, wparam, lparam)
        }
    }
}

/// The suggestion card's painting and clicks.
pub unsafe fn card_message(owner: HWND, card: HWND, message: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    match message {
        WM_PAINT => {
            let mut paint = PAINTSTRUCT::default();
            let hdc = BeginPaint(card, &mut paint);
            with_app(|app| app.overlay.paint_card(hdc));
            let _ = EndPaint(card, &paint);
            LRESULT(0)
        }
        WM_LBUTTONDOWN | WM_LBUTTONUP => {
            let (x, y) = overlay::unpack_point(lparam);
            let action = with_app(|app| app.overlay.card_mouse(x, y, message == WM_LBUTTONDOWN)).flatten();
            match action {
                Some(CardAction::Accept(id)) => {
                    with_app(|app| {
                        app.overlay.clear();
                        let _ = app.commands.send(Command::Accept(id));
                    });
                }
                Some(CardAction::Dismiss(id)) => {
                    with_app(|app| {
                        app.overlay.close_card();
                        let _ = app.commands.send(Command::Dismiss(id));
                    });
                }
                Some(CardAction::Settings) => {
                    let target = GetForegroundWindow();
                    let prepared = with_app(|app| {
                        app.overlay.pin_card();
                        app.card_app = system::process_of_window(target).filter(|a| a.process_id != std::process::id());
                        (app.card_menu(), app.overlay.gear_screen_point())
                    });
                    if let Some((menu, point)) = prepared {
                        handle_menu_command(track(owner, menu, point, Some(target)));
                    }
                }
                None => {}
            }
            LRESULT(0)
        }
        WM_SETCURSOR => {
            let _ = SetCursor(LoadCursorW(None, IDC_ARROW).ok());
            LRESULT(1)
        }
        _ => DefWindowProcW(card, message, wparam, lparam),
    }
}

/// A blue rounded square with a white check mark, drawn at `size` pixels.
fn make_icon(size: i32) -> HICON {
    let n = size as usize;
    let mut pixels = vec![0u32; n * n];
    let samples = 4;
    let s = size as f64;
    let distance_to_segment = |px: f64, py: f64, (ax, ay): (f64, f64), (bx, by): (f64, f64)| {
        let (dx, dy) = (bx - ax, by - ay);
        let t = (((px - ax) * dx + (py - ay) * dy) / (dx * dx + dy * dy)).clamp(0.0, 1.0);
        ((px - ax - t * dx).powi(2) + (py - ay - t * dy).powi(2)).sqrt()
    };
    let (a, b, c) = ((0.27 * s, 0.52 * s), (0.43 * s, 0.68 * s), (0.74 * s, 0.34 * s));
    let (radius, stroke) = (0.22 * s, 0.075 * s);
    for y in 0..n {
        for x in 0..n {
            let (mut inside, mut check) = (0, 0);
            for sy in 0..samples {
                for sx in 0..samples {
                    let px = x as f64 + (sx as f64 + 0.5) / samples as f64;
                    let py = y as f64 + (sy as f64 + 0.5) / samples as f64;
                    let qx = (px - s / 2.0).abs() - (s / 2.0 - 0.5 - radius);
                    let qy = (py - s / 2.0).abs() - (s / 2.0 - 0.5 - radius);
                    let outside = (qx.max(0.0).powi(2) + qy.max(0.0).powi(2)).sqrt() + qx.max(qy).min(0.0) - radius;
                    if outside <= 0.0 {
                        inside += 1;
                        if distance_to_segment(px, py, a, b) <= stroke || distance_to_segment(px, py, b, c) <= stroke {
                            check += 1;
                        }
                    }
                }
            }
            let total = (samples * samples) as u32;
            let alpha = inside as u32 * 255 / total;
            let white = check as u32 * 255 / total;
            let blend = |base: u32| (base * (inside as u32 - check as u32) / total) + white;
            let (r, g, b) = (blend(0x00), blend(0x67), blend(0xC0));
            pixels[y * n + x] = (alpha << 24) | (r << 16) | (g << 8) | b;
        }
    }
    unsafe {
        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: size,
                biHeight: -size,
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        let mut bits: *mut std::ffi::c_void = std::ptr::null_mut();
        let screen = GetDC(None);
        let color = CreateDIBSection(Some(screen), &info, DIB_RGB_COLORS, &mut bits, None, 0).unwrap_or_default();
        ReleaseDC(None, screen);
        if !bits.is_null() {
            std::ptr::copy_nonoverlapping(pixels.as_ptr(), bits as *mut u32, pixels.len());
        }
        let mask = CreateBitmap(size, size, 1, 1, None);
        let icon = ICONINFO { fIcon: true.into(), xHotspot: 0, yHotspot: 0, hbmMask: mask, hbmColor: color };
        let handle = CreateIconIndirect(&icon).unwrap_or_default();
        let _ = DeleteObject(color.into());
        let _ = DeleteObject(mask.into());
        handle
    }
}
