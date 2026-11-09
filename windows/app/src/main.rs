#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
mod app;
#[cfg(windows)]
mod edit;
#[cfg(windows)]
mod overlay;
#[cfg(windows)]
mod spell;
#[cfg(windows)]
mod system;
#[cfg(windows)]
mod uia;

#[cfg(windows)]
fn main() {
    app::run();
}

#[cfg(not(windows))]
fn main() {
    eprintln!("GrammarChecker for Windows only runs on Windows.");
    std::process::exit(1);
}
