//! End-to-end tests for the Windows app. Launches GrammarChecker with a
//! scripted model and Notepad, types with real keyboard input, and checks what
//! the user would see: the underlines GrammarChecker reports in its state
//! file, its suggestion card, and Notepad's text.
//!
//! Usage: grammar-checker-system-tests --app GrammarChecker.exe --work DIR

#[cfg(windows)]
mod driver;

#[cfg(windows)]
fn main() {
    std::process::exit(driver::run());
}

#[cfg(not(windows))]
fn main() {
    eprintln!("The system tests drive Windows applications and only run on Windows.");
    std::process::exit(1);
}
