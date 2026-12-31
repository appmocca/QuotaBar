use reqwest::{Client, Proxy};
use std::collections::HashMap;
use std::process::Stdio;
use std::time::Duration;
use tokio::process::Command;

#[derive(Clone)]
pub struct HttpClients {
    pub direct: Client,
    pub overseas: Client,
    pub proxy_url: Option<String>,
}

use std::path::PathBuf;

pub fn home_dir() -> String {
    std::env::var("HOME").unwrap_or_else(|_| ".".to_string())
}

pub fn candidate_bin_dirs() -> Vec<PathBuf> {
    let home = home_dir();
    let mut dirs = vec![
        PathBuf::from(format!("{home}/.local/bin")),
        PathBuf::from("/opt/homebrew/bin"),
        PathBuf::from("/usr/local/bin"),
        PathBuf::from("/Applications/Antigravity.app/Contents/Resources/app/bin"),
        PathBuf::from(format!("{home}/.bun/bin")),
        PathBuf::from(format!("{home}/.cargo/bin")),
    ];

    // Include highest installed NVM node version if present
    let nvm_root = PathBuf::from(format!("{home}/.nvm/versions/node"));
    if let Ok(entries) = std::fs::read_dir(&nvm_root) {
        let mut versions: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path().join("bin"))
            .filter(|p| p.is_dir())
            .collect();
        versions.sort();
        if let Some(latest) = versions.pop() {
            dirs.push(latest);
        }
    }

    if let Ok(sys_path) = std::env::var("PATH") {
        for part in sys_path.split(':') {
            let trimmed = part.trim();
            if !trimmed.is_empty() {
                let pb = PathBuf::from(trimmed);
                if !dirs.contains(&pb) {
                    dirs.push(pb);
                }
            }
        }
    }

    dirs
}

pub fn resolve_cli_bin(name: &str) -> Option<PathBuf> {
    use std::os::unix::fs::PermissionsExt;
    for dir in candidate_bin_dirs() {
        let candidate = dir.join(name);
        if let Ok(meta) = std::fs::metadata(&candidate) {
            if meta.is_file() && (meta.permissions().mode() & 0o111 != 0) {
                return Some(candidate);
            }
        }
    }
    None
}

pub fn full_path_env() -> String {
    let mut parts: Vec<String> = candidate_bin_dirs()
        .into_iter()
        .filter(|p| p.is_dir())
        .map(|p| p.to_string_lossy().to_string())
        .collect();
    for base in ["/usr/bin", "/bin", "/usr/sbin", "/sbin"] {
        let s = base.to_string();
        if !parts.contains(&s) {
            parts.push(s);
        }
    }
    parts.join(":")
}

pub async fn detect_system_proxy() -> Option<String> {
    let fut = Command::new("/usr/sbin/scutil")
        .arg("--proxy")
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output();

    if let Ok(Ok(out)) = tokio::time::timeout(Duration::from_secs(2), fut).await {
        if out.status.success() {
            let text = String::from_utf8_lossy(&out.stdout);
            if let Some(proxy) = parse_scutil_proxy(&text) {
                return Some(proxy);
            }
        }
    }

    for var in ["HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy"] {
        if let Ok(val) = std::env::var(var) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

fn parse_scutil_proxy(text: &str) -> Option<String> {
    let mut map: HashMap<String, String> = HashMap::new();
    for line in text.lines() {
        let line = line.trim();
        if let Some((k, v)) = line.split_once(" : ") {
            map.insert(k.trim().to_string(), v.trim().to_string());
        }
    }

    if map.get("HTTPEnable").map(|s| s.as_str()) == Some("1") {
        if let (Some(host), Some(port)) = (map.get("HTTPProxy"), map.get("HTTPPort")) {
            if !host.is_empty() && !port.is_empty() {
                return Some(format!("http://{host}:{port}"));
            }
        }
    }

    if map.get("HTTPSEnable").map(|s| s.as_str()) == Some("1") {
        if let (Some(host), Some(port)) = (map.get("HTTPSProxy"), map.get("HTTPSPort")) {
            if !host.is_empty() && !port.is_empty() {
                return Some(format!("http://{host}:{port}"));
            }
        }
    }

    if map.get("SOCKSEnable").map(|s| s.as_str()) == Some("1") {
        if let (Some(host), Some(port)) = (map.get("SOCKSProxy"), map.get("SOCKSPort")) {
            if !host.is_empty() && !port.is_empty() {
                return Some(format!("socks5h://{host}:{port}"));
            }
        }
    }

    None
}

pub async fn build_clients() -> HttpClients {
    let proxy_url = detect_system_proxy().await;
    let direct = Client::builder()
        .no_proxy()
        .timeout(Duration::from_secs(12))
        .build()
        .unwrap_or_else(|_| Client::new());

    let overseas = if let Some(ref p) = proxy_url {
        match Proxy::all(p) {
            Ok(proxy) => Client::builder()
                .proxy(proxy)
                .timeout(Duration::from_secs(12))
                .build()
                .unwrap_or_else(|_| direct.clone()),
            Err(_) => direct.clone(),
        }
    } else {
        direct.clone()
    };

    HttpClients {
        direct,
        overseas,
        proxy_url,
    }
}

pub fn apply_child_env(cmd: &mut Command, use_proxy: bool, proxy_url: Option<&str>) {
    cmd.env("PATH", full_path_env());
    cmd.env("NO_COLOR", "1");
    for k in [
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "ALL_PROXY",
        "http_proxy",
        "https_proxy",
        "all_proxy",
    ] {
        cmd.env_remove(k);
    }
    if use_proxy {
        if let Some(p) = proxy_url {
            cmd.env("HTTP_PROXY", p);
            cmd.env("HTTPS_PROXY", p);
            cmd.env("ALL_PROXY", p);
            cmd.env("http_proxy", p);
            cmd.env("https_proxy", p);
            cmd.env("all_proxy", p);
            cmd.env("NO_PROXY", "localhost,127.0.0.1");
            cmd.env("no_proxy", "localhost,127.0.0.1");
        }
    }
}

pub fn percent_encode(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for b in input.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char);
            }
            _ => {
                out.push('%');
                out.push_str(&format!("{:02X}", b));
            }
        }
    }
    out
}
