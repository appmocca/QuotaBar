use crate::models::{AppPayload, Settings};
use crate::proxy::home_dir;
use std::fs;
use std::path::PathBuf;

pub fn app_support_dir() -> PathBuf {
    PathBuf::from(home_dir()).join("Library/Application Support/QuotaBar")
}

pub fn settings_path() -> PathBuf {
    app_support_dir().join("settings.json")
}

pub fn snapshot_path() -> PathBuf {
    app_support_dir().join("snapshot.json")
}

pub fn launch_agent_path() -> PathBuf {
    PathBuf::from(home_dir()).join("Library/LaunchAgents/io.github.appmocca.quotabar.plist")
}

pub fn load_settings() -> Settings {
    let path = settings_path();
    fs::read_to_string(path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

#[allow(dead_code)]
pub fn save_settings(settings: &Settings) {
    let dir = app_support_dir();
    let _ = fs::create_dir_all(&dir);
    let path = settings_path();
    let tmp = dir.join("settings.json.tmp");
    if let Ok(json) = serde_json::to_string_pretty(settings) {
        if fs::write(&tmp, json).is_ok() {
            let _ = fs::rename(tmp, path);
        }
    }
}

#[allow(dead_code)]
pub fn load_snapshot() -> Option<AppPayload> {
    let path = snapshot_path();
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str(&raw).ok()
}

pub fn save_snapshot(payload: &AppPayload) {
    let dir = app_support_dir();
    let _ = fs::create_dir_all(&dir);
    let path = snapshot_path();
    let tmp = dir.join("snapshot.json.tmp");
    if let Ok(json) = serde_json::to_string(payload) {
        if fs::write(&tmp, json).is_ok() {
            let _ = fs::rename(tmp, path);
        }
    }
}

pub fn is_autostart_enabled() -> bool {
    launch_agent_path().exists()
}

#[allow(dead_code)]
pub fn set_autostart(enabled: bool) -> Result<(), String> {
    let plist_path = launch_agent_path();
    if !enabled {
        if plist_path.exists() {
            fs::remove_file(&plist_path).map_err(|e| e.to_string())?;
        }
        return Ok(());
    }

    let app_exec = PathBuf::from("/Applications/QuotaBar.app/Contents/MacOS/QuotaBar");
    let exec_path = if app_exec.exists() {
        app_exec
    } else {
        std::env::current_exe().map_err(|e| e.to_string())?
    };

    if let Some(parent) = plist_path.parent() {
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }

    let plist = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>io.github.appmocca.quotabar</string>
    <key>ProgramArguments</key>
    <array>
        <string>{}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
"#,
        exec_path.to_string_lossy()
    );

    fs::write(&plist_path, plist).map_err(|e| e.to_string())?;
    Ok(())
}
