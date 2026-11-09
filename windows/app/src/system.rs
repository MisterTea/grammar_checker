//! Process setup and small Windows services.

use std::cell::Cell;
use std::ffi::c_void;
use std::path::{Path, PathBuf};

use windows::core::{HSTRING, PCWSTR, PWSTR};
use windows::Win32::Foundation::{CloseHandle, GetLastError, ERROR_ALREADY_EXISTS, HANDLE, HWND, MAX_PATH};
use windows::Win32::Storage::FileSystem::{GetFileVersionInfoSizeW, GetFileVersionInfoW, VerQueryValueW};
use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};
use windows::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation, SetInformationJobObject,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};
use windows::Win32::System::Registry::{
    RegDeleteKeyValueW, RegGetValueW, RegSetKeyValueW, HKEY_CURRENT_USER, REG_SZ, RRF_RT_REG_SZ,
};
use windows::Win32::System::Threading::{
    CreateMutexW, GetCurrentProcess, OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32,
    PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows::Win32::UI::HiDpi::{SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};
use windows::Win32::UI::WindowsAndMessaging::{GetForegroundWindow, GetWindowThreadProcessId};

thread_local! {
    static COM_READY: Cell<bool> = const { Cell::new(false) };
}

/// Joins the thread to the multithreaded apartment, once.
pub fn ensure_com() {
    COM_READY.with(|ready| {
        if !ready.get() {
            let _ = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
            ready.set(true);
        }
    });
}

pub fn enable_dpi_awareness() {
    let _ = unsafe { SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
}

/// Returns false if another instance holds the lock.
pub fn acquire_single_instance(name: &str) -> bool {
    let handle = unsafe { CreateMutexW(None, true, &HSTRING::from(name)) };
    match handle {
        // The handle stays open, holding the lock, for the life of the process.
        Ok(_) if unsafe { GetLastError() } != ERROR_ALREADY_EXISTS => true,
        Ok(handle) => {
            let _ = unsafe { CloseHandle(handle) };
            false
        }
        Err(_) => true,
    }
}

/// Puts this process in a job that is closed, killing llama-server with it,
/// when the app exits for any reason.
pub fn kill_children_on_exit() {
    unsafe {
        let Ok(job) = CreateJobObjectW(None, PCWSTR::null()) else { return };
        let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        let set = SetInformationJobObject(
            job,
            JobObjectExtendedLimitInformation,
            &limits as *const _ as *const c_void,
            std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        );
        if set.is_err() || AssignProcessToJobObject(job, GetCurrentProcess()).is_err() {
            log::warn!("could not create the process job; llama-server may outlive a crash");
            let _ = CloseHandle(job);
        }
        // The handle stays open until the process exits.
    }
}

pub fn data_directory() -> PathBuf {
    let base = std::env::var_os("LOCALAPPDATA").map(PathBuf::from).unwrap_or_else(std::env::temp_dir);
    base.join("GrammarChecker")
}

pub fn llama_server_path() -> PathBuf {
    if let Some(path) = std::env::var_os("GRAMMAR_CHECKER_LLAMA_SERVER") {
        return PathBuf::from(path);
    }
    let exe = std::env::current_exe().unwrap_or_default();
    exe.parent().unwrap_or(Path::new(".")).join("llama").join("llama-server.exe")
}

pub struct ForegroundApp {
    /// Lowercase executable name, such as "notepad.exe".
    pub exe: String,
    pub name: String,
    pub process_id: u32,
}

pub fn foreground_app() -> Option<ForegroundApp> {
    let window = unsafe { GetForegroundWindow() };
    process_of_window(window)
}

pub fn process_of_window(window: HWND) -> Option<ForegroundApp> {
    if window.is_invalid() {
        return None;
    }
    let mut process_id = 0u32;
    unsafe { GetWindowThreadProcessId(window, Some(&mut process_id)) };
    let path = process_path(process_id)?;
    let exe = path.file_name()?.to_string_lossy().to_lowercase();
    let name = file_description(&path).unwrap_or_else(|| {
        path.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| exe.clone())
    });
    Some(ForegroundApp { exe, name, process_id })
}

fn process_path(process_id: u32) -> Option<PathBuf> {
    unsafe {
        let process: HANDLE = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, process_id).ok()?;
        let mut buffer = [0u16; MAX_PATH as usize * 4];
        let mut length = buffer.len() as u32;
        let result = QueryFullProcessImageNameW(process, PROCESS_NAME_WIN32, PWSTR(buffer.as_mut_ptr()), &mut length);
        let _ = CloseHandle(process);
        result.ok()?;
        Some(PathBuf::from(String::from_utf16_lossy(&buffer[..length as usize])))
    }
}

/// The executable's "FileDescription", which is its product name.
fn file_description(path: &Path) -> Option<String> {
    unsafe {
        let path = HSTRING::from(path.as_os_str());
        let size = GetFileVersionInfoSizeW(&path, None);
        if size == 0 {
            return None;
        }
        let mut data = vec![0u8; size as usize];
        GetFileVersionInfoW(&path, None, size, data.as_mut_ptr() as *mut c_void).ok()?;
        let mut translation: *mut c_void = std::ptr::null_mut();
        let mut length = 0u32;
        let language = if VerQueryValueW(
            data.as_ptr() as *const c_void,
            &HSTRING::from(r"\VarFileInfo\Translation"),
            &mut translation,
            &mut length,
        )
        .as_bool()
            && length >= 4
        {
            let pair = translation as *const u16;
            format!("{:04x}{:04x}", *pair, *pair.add(1))
        } else {
            "040904b0".to_owned()
        };
        let mut value: *mut c_void = std::ptr::null_mut();
        let query = HSTRING::from(format!(r"\StringFileInfo\{language}\FileDescription"));
        if !VerQueryValueW(data.as_ptr() as *const c_void, &query, &mut value, &mut length).as_bool() || length <= 1 {
            return None;
        }
        let text = std::slice::from_raw_parts(value as *const u16, length as usize - 1);
        let text = String::from_utf16_lossy(text).trim().to_owned();
        (!text.is_empty()).then_some(text)
    }
}

const RUN_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
const RUN_VALUE: &str = "GrammarChecker";

fn launch_command() -> String {
    format!("\"{}\"", std::env::current_exe().unwrap_or_default().display())
}

pub fn launch_at_login_enabled() -> bool {
    let mut buffer = [0u16; 1024];
    let mut size = (buffer.len() * 2) as u32;
    let result = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            &HSTRING::from(RUN_KEY),
            &HSTRING::from(RUN_VALUE),
            RRF_RT_REG_SZ,
            None,
            Some(buffer.as_mut_ptr() as *mut c_void),
            Some(&mut size),
        )
    };
    if result.is_err() {
        return false;
    }
    let value = String::from_utf16_lossy(&buffer[..(size as usize / 2).saturating_sub(1)]);
    value.eq_ignore_ascii_case(&launch_command())
}

pub fn set_launch_at_login(enabled: bool) -> Result<(), String> {
    let result = unsafe {
        if enabled {
            let command: Vec<u16> = launch_command().encode_utf16().chain(Some(0)).collect();
            RegSetKeyValueW(
                HKEY_CURRENT_USER,
                &HSTRING::from(RUN_KEY),
                &HSTRING::from(RUN_VALUE),
                REG_SZ.0,
                Some(command.as_ptr() as *const c_void),
                (command.len() * 2) as u32,
            )
        } else {
            RegDeleteKeyValueW(HKEY_CURRENT_USER, &HSTRING::from(RUN_KEY), &HSTRING::from(RUN_VALUE))
        }
    };
    result.ok().map_err(|error| error.message())
}
