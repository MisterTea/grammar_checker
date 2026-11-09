use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

/// The user's choices, saved as JSON next to the model.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Settings {
    pub checking_enabled: bool,
    pub did_configure_launch_at_login: bool,
    /// Applications where checking is turned off: lowercase executable name
    /// to display name.
    pub disabled_apps: BTreeMap<String, String>,
}

impl Default for Settings {
    fn default() -> Self {
        Settings { checking_enabled: true, did_configure_launch_at_login: false, disabled_apps: BTreeMap::new() }
    }
}

pub struct SettingsStore {
    path: Option<PathBuf>,
    settings: Settings,
}

impl SettingsStore {
    /// Reads `path`; a missing or unreadable file gives the defaults.
    pub fn open(path: &Path) -> Self {
        let settings = fs::read(path).ok().and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or_default();
        SettingsStore { path: Some(path.to_owned()), settings }
    }

    /// Settings that are never saved, for system tests.
    pub fn in_memory() -> Self {
        SettingsStore { path: None, settings: Settings::default() }
    }

    pub fn get(&self) -> &Settings {
        &self.settings
    }

    pub fn update(&mut self, change: impl FnOnce(&mut Settings)) {
        change(&mut self.settings);
        let Some(path) = &self.path else { return };
        if let Some(directory) = path.parent() {
            let _ = fs::create_dir_all(directory);
        }
        let temporary = path.with_extension("json.tmp");
        let data = serde_json::to_vec_pretty(&self.settings).expect("settings serialize");
        if fs::write(&temporary, data).is_ok() {
            let _ = fs::rename(&temporary, path);
        }
    }

    pub fn is_disabled(&self, app: &str) -> bool {
        self.settings.disabled_apps.contains_key(&app.to_lowercase())
    }

    pub fn disable(&mut self, app: &str, name: &str) {
        self.update(|s| {
            s.disabled_apps.insert(app.to_lowercase(), name.to_owned());
        });
    }

    pub fn enable(&mut self, app: &str) {
        self.update(|s| {
            s.disabled_apps.remove(&app.to_lowercase());
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saves_and_reopens() {
        let path = std::env::temp_dir().join(format!("grammar-settings-{}/settings.json", std::process::id()));
        let _ = fs::remove_file(&path);
        let mut store = SettingsStore::open(&path);
        assert!(store.get().checking_enabled);
        store.disable("WINWORD.EXE", "Microsoft Word");
        store.update(|s| s.checking_enabled = false);
        let reopened = SettingsStore::open(&path);
        assert!(reopened.is_disabled("winword.exe"));
        assert!(!reopened.get().checking_enabled);
        let mut reopened = reopened;
        reopened.enable("winword.exe");
        assert!(!SettingsStore::open(&path).is_disabled("WINWORD.EXE"));
    }
}
