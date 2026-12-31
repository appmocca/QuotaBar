use crate::models::{clamp_pct, sanitize_text, QuotaEntry, QuotaWindow};
use crate::proxy::{apply_child_env, home_dir, percent_encode, resolve_cli_bin, HttpClients};
use chrono::{DateTime, TimeZone, Utc};
use reqwest::header::{ACCEPT, AUTHORIZATION, CONTENT_TYPE, USER_AGENT};
use rusqlite::{params, Connection, OpenFlags};
use serde_json::Value;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::process::Stdio;
use std::time::Duration;
use tokio::process::Command;

const CODEX_CLIENT_ID: &str = "app_EMoamEEZ73f0CkXaXp7hrann";
const CODEX_USAGE_URL: &str = "https://chatgpt.com/backend-api/wham/usage";
const CODEX_TOKEN_URL: &str = "https://auth.openai.com/oauth/token";
const OPENCODE_CLIENT_ID: &str = "opencode-cli";
const OPENCODE_DEFAULT_SERVER: &str = "https://opencode.ai/console";

pub fn relogin_command_for(id: &str) -> Option<&'static str> {
    match id {
        "agy_gemini" | "agy_claude" => Some("agy login"),
        "codex" => Some("codex login"),
        "opencode" => Some("opencode auth login"),
        "ark" => Some("arkcli auth login"),
        "bailian" => Some("bl auth login"),
        _ => None,
    }
}

pub async fn collect_all_quotas(clients: &HttpClients) -> Vec<QuotaEntry> {
    let (agy_res, codex_res, opencode_res, ark_res, bailian_res) = tokio::join!(
        collect_agy(clients),
        collect_codex(clients),
        collect_opencode(clients),
        collect_ark(clients),
        collect_bailian(clients),
    );

    let mut out = Vec::with_capacity(6);
    out.extend(agy_res);
    out.push(codex_res);
    out.push(opencode_res);
    out.push(ark_res);
    out.push(bailian_res);
    out.retain(|e| e.status != "not_installed");
    if out.is_empty() {
        out.push(make_error_entry(
            "none",
            "N/A",
            "未检测到本机 AI 工具",
            "error",
            "请先安装并登录 Antigravity / Codex / OpenCode / Ark / 百炼 CLI",
        ));
    }
    out
}

fn finalize_entry(mut e: QuotaEntry) -> QuotaEntry {
    let order = |k: &str| match k {
        "5h" => 0,
        "weekly" => 1,
        "monthly" => 2,
        _ => 9,
    };
    e.windows.sort_by_key(|w| order(&w.key));
    e.primary_percent = e
        .windows
        .iter()
        .find(|w| w.key == "5h")
        .or_else(|| e.windows.first())
        .map(|w| w.used_percent);
    e.max_percent = e
        .windows
        .iter()
        .map(|w| w.used_percent)
        .fold(None, |acc: Option<f64>, x| Some(acc.map_or(x, |a| a.max(x))));
    e
}

fn make_error_entry(id: &str, short_tag: &str, name: &str, status: &str, msg: &str) -> QuotaEntry {
    QuotaEntry {
        id: id.to_string(),
        short_tag: short_tag.to_string(),
        name: name.to_string(),
        plan: None,
        status: status.to_string(),
        message: Some(sanitize_text(msg)),
        windows: Vec::new(),
        primary_percent: None,
        max_percent: None,
        relogin_supported: relogin_command_for(id).is_some(),
    }
}

fn parse_reset_iso(val: Option<&Value>) -> Option<String> {
    let v = val?;
    if let Some(s) = v.as_str() {
        let trimmed = s.trim();
        if trimmed.is_empty() {
            return None;
        }
        if let Ok(dt) = DateTime::parse_from_rfc3339(trimmed) {
            return Some(dt.with_timezone(&Utc).to_rfc3339());
        }
        if let Ok(n) = trimmed.parse::<f64>() {
            return unix_to_iso(n);
        }
        return None;
    }
    if let Some(n) = v.as_f64() {
        return unix_to_iso(n);
    }
    if let Some(n) = v.as_i64() {
        return unix_to_iso(n as f64);
    }
    None
}

fn unix_to_iso(n: f64) -> Option<String> {
    if !n.is_finite() || n <= 0.0 {
        return None;
    }
    let ms = if n < 1e12 { (n * 1000.0) as i64 } else { n as i64 };
    Utc.timestamp_millis_opt(ms).single().map(|d| d.to_rfc3339())
}

fn compute_pace_percent(window_key: &str, reset_iso: Option<&str>) -> Option<f64> {
    let iso = reset_iso?;
    let reset_dt = DateTime::parse_from_rfc3339(iso).ok()?.with_timezone(&Utc);
    let total_secs = match window_key {
        "5h" => 18_000.0,
        "weekly" => 604_800.0,
        "monthly" => 30.0 * 86_400.0,
        _ => return None,
    };
    let rem = (reset_dt - Utc::now()).num_milliseconds() as f64 / 1000.0;
    let clamped_rem = rem.clamp(0.0, total_secs);
    let elapsed_pct = ((total_secs - clamped_rem) / total_secs) * 100.0;
    Some(clamp_pct(elapsed_pct))
}

fn make_window(
    key: &str,
    label: &str,
    used_percent: f64,
    reset_at: Option<String>,
    detail: Option<String>,
) -> QuotaWindow {
    let pace_percent = compute_pace_percent(key, reset_at.as_deref());
    QuotaWindow {
        key: key.to_string(),
        label: label.to_string(),
        used_percent: clamp_pct(used_percent),
        pace_percent,
        reset_at,
        detail,
    }
}

fn extract_json_object(stdout: &str) -> Result<Value, String> {
    let s = stdout.trim();
    if s.is_empty() {
        return Err("输出为空".to_string());
    }
    if let Ok(v) = serde_json::from_str::<Value>(s) {
        return Ok(v);
    }
    if let (Some(start), Some(end)) = (s.find('{'), s.rfind('}')) {
        if end > start {
            return serde_json::from_str::<Value>(&s[start..=end])
                .map_err(|e| format!("JSON 解析失败: {e}"));
        }
    }
    Err("stdout 不是有效 JSON".to_string())
}

fn format_number_compact(n: f64) -> String {
    if !n.is_finite() {
        return "0".to_string();
    }
    let rounded = n.round() as i64;
    let s = rounded.abs().to_string();
    let mut out = String::new();
    for (i, ch) in s.chars().rev().enumerate() {
        if i > 0 && i % 3 == 0 {
            out.push(',');
        }
        out.push(ch);
    }
    let formatted: String = out.chars().rev().collect();
    if rounded < 0 {
        format!("-{formatted}")
    } else {
        formatted
    }
}

fn looks_like_auth_err(text: &str) -> bool {
    let low = text.to_lowercase();
    [
        "sign in",
        "not signed",
        "not logged",
        "login",
        "unauth",
        "expired",
        "credential",
        "auth_required",
        "keyring",
        "token",
        "oauth",
        "sts",
    ]
    .iter()
    .any(|kw| low.contains(kw))
}

async fn run_cli(
    bin: &str,
    args: &[&str],
    use_proxy: bool,
    proxy_url: Option<&str>,
    extra_env: &[(&str, &str)],
    timeout_secs: u64,
) -> Result<(bool, String, String, Option<i32>), String> {
    let mut cmd = Command::new(bin);
    cmd.args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    apply_child_env(&mut cmd, use_proxy, proxy_url);
    for (k, v) in extra_env {
        cmd.env(k, v);
    }

    let out = tokio::time::timeout(Duration::from_secs(timeout_secs), cmd.output())
        .await
        .map_err(|_| "请求超时".to_string())?
        .map_err(|e| format!("无法启动命令: {e}"))?;

    let stdout = String::from_utf8_lossy(&out.stdout).to_string();
    let stderr = String::from_utf8_lossy(&out.stderr).to_string();
    Ok((out.status.success(), stdout, stderr, out.status.code()))
}

async fn collect_agy(clients: &HttpClients) -> Vec<QuotaEntry> {
    let Some(agy_path) = resolve_cli_bin("agy") else {
        return vec![
            make_error_entry("agy_gemini", "AGY", "Antigravity · Gemini", "not_installed", "未安装 agy"),
            make_error_entry("agy_claude", "CLD", "Antigravity · Claude", "not_installed", "未安装 agy"),
        ];
    };
    let agy_bin = agy_path.to_string_lossy().to_string();
    let res = run_cli(
        &agy_bin,
        &["usage", "--json"],
        true,
        clients.proxy_url.as_deref(),
        &[],
        20,
    )
    .await;

    let (ok, stdout, stderr, code) = match res {
        Ok(v) => v,
        Err(msg) => {
            return vec![
                make_error_entry("agy_gemini", "AGY", "Antigravity · Gemini", "error", &msg),
                make_error_entry("agy_claude", "CLD", "Antigravity · Claude", "error", &msg),
            ];
        }
    };

    if !ok {
        let combined = format!("{stderr} {stdout}");
        let st = if looks_like_auth_err(&combined) {
            "auth_required"
        } else {
            "error"
        };
        let msg = if st == "auth_required" {
            "等待登录授权".to_string()
        } else if !combined.trim().is_empty() {
            combined
        } else {
            format!("agy 退出码 {:?}", code)
        };
        return vec![
            make_error_entry("agy_gemini", "AGY", "Antigravity · Gemini", st, &msg),
            make_error_entry("agy_claude", "CLD", "Antigravity · Claude", st, &msg),
        ];
    }

    let data = match extract_json_object(&stdout) {
        Ok(d) => d,
        Err(msg) => {
            return vec![
                make_error_entry("agy_gemini", "AGY", "Antigravity · Gemini", "error", &msg),
                make_error_entry("agy_claude", "CLD", "Antigravity · Claude", "error", &msg),
            ];
        }
    };

    if let Some(status) = data.get("status").and_then(|v| v.as_str()) {
        if status != "SUCCESS" {
            let msg = data
                .get("response")
                .or_else(|| data.get("error"))
                .and_then(|v| v.as_str())
                .unwrap_or(status);
            let st = if looks_like_auth_err(msg) {
                "auth_required"
            } else {
                "error"
            };
            return vec![
                make_error_entry("agy_gemini", "AGY", "Antigravity · Gemini", st, msg),
                make_error_entry("agy_claude", "CLD", "Antigravity · Claude", st, msg),
            ];
        }
    }

    let groups = data
        .pointer("/command/data/groups")
        .and_then(|v| v.as_array());

    let Some(groups) = groups else {
        let msg = "未返回配额分组";
        return vec![
            make_error_entry("agy_gemini", "AGY", "Antigravity · Gemini", "auth_required", msg),
            make_error_entry("agy_claude", "CLD", "Antigravity · Claude", "auth_required", msg),
        ];
    };

    let mut gemini_entry: Option<QuotaEntry> = None;
    let mut claude_entry: Option<QuotaEntry> = None;

    for g in groups {
        let gname = g.get("name").and_then(|v| v.as_str()).unwrap_or("");
        let low = gname.to_lowercase();
        let buckets = g
            .get("buckets")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();

        let mut windows = Vec::new();
        for b in buckets {
            let w_raw = b.get("window").and_then(|v| v.as_str()).unwrap_or("");
            let id_raw = b.get("id").and_then(|v| v.as_str()).unwrap_or("");
            let (key, label) = if w_raw == "5h" || id_raw.to_lowercase().contains("5h") {
                ("5h", "5h")
            } else if w_raw == "weekly" || id_raw.to_lowercase().contains("weekly") {
                ("weekly", "周")
            } else {
                continue;
            };
            let Some(rem_frac) = b.get("remaining_fraction").and_then(|v| v.as_f64()) else {
                continue;
            };
            let used = (1.0 - rem_frac) * 100.0;
            let reset_at = parse_reset_iso(b.get("reset_time"));
            windows.push(make_window(key, label, used, reset_at, None));
        }

        if low.contains("gemini") {
            gemini_entry = Some(finalize_entry(QuotaEntry {
                id: "agy_gemini".to_string(),
                short_tag: "AGY".to_string(),
                name: "Antigravity · Gemini".to_string(),
                plan: Some("Ultra".to_string()),
                status: "ok".to_string(),
                message: None,
                windows,
                primary_percent: None,
                max_percent: None,
                relogin_supported: true,
            }));
        } else if low.contains("claude") || low.contains("gpt") {
            claude_entry = Some(finalize_entry(QuotaEntry {
                id: "agy_claude".to_string(),
                short_tag: "CLD".to_string(),
                name: "Antigravity · Claude".to_string(),
                plan: Some("Ultra".to_string()),
                status: "ok".to_string(),
                message: None,
                windows,
                primary_percent: None,
                max_percent: None,
                relogin_supported: true,
            }));
        }
    }

    vec![
        gemini_entry.unwrap_or_else(|| {
            make_error_entry("agy_gemini", "AGY", "Antigravity · Gemini", "error", "缺少 Gemini 分组")
        }),
        claude_entry.unwrap_or_else(|| {
            make_error_entry("agy_claude", "CLD", "Antigravity · Claude", "error", "缺少 Claude 分组")
        }),
    ]
}

async fn collect_codex(clients: &HttpClients) -> QuotaEntry {
    let auth_path = PathBuf::from(home_dir()).join(".codex/auth.json");
    if !auth_path.exists() && resolve_cli_bin("codex").is_none() {
        return make_error_entry("codex", "CDX", "OpenAI Codex", "not_installed", "未安装 Codex");
    }
    let raw = match fs::read_to_string(&auth_path) {
        Ok(s) => s,
        Err(_) => {
            return make_error_entry(
                "codex",
                "CDX",
                "OpenAI Codex",
                "auth_required",
                "未找到 ~/.codex/auth.json",
            );
        }
    };

    let mut auth_json: Value = match serde_json::from_str(&raw) {
        Ok(v) => v,
        Err(_) => {
            return make_error_entry(
                "codex",
                "CDX",
                "OpenAI Codex",
                "error",
                "Codex 凭据文件格式异常",
            );
        }
    };

    let (nested, access_token, refresh_token, account_id, client_id) = extract_codex_tokens(&auth_json);
    let Some(mut access_token) = access_token else {
        return make_error_entry(
            "codex",
            "CDX",
            "OpenAI Codex",
            "auth_required",
            "Codex 凭据缺少 access_token",
        );
    };

    let mut resp = match fetch_codex_usage(clients, &access_token, account_id.as_deref()).await {
        Ok(r) => r,
        Err(msg) => return make_error_entry("codex", "CDX", "OpenAI Codex", "error", &msg),
    };

    if resp.status().as_u16() == 401 {
        if let Some(ref rt) = refresh_token {
            match refresh_codex_token(clients, rt, &client_id).await {
                Ok(new_tok) => {
                    if let Some(new_at) = new_tok.get("access_token").and_then(|v| v.as_str()) {
                        access_token = new_at.to_string();
                        update_codex_auth_file(&auth_path, &mut auth_json, nested, &new_tok);
                        match fetch_codex_usage(clients, &access_token, account_id.as_deref()).await {
                            Ok(r) => resp = r,
                            Err(msg) => {
                                return make_error_entry("codex", "CDX", "OpenAI Codex", "error", &msg);
                            }
                        }
                    }
                }
                Err(msg) => {
                    return make_error_entry(
                        "codex",
                        "CDX",
                        "OpenAI Codex",
                        "auth_required",
                        &msg,
                    );
                }
            }
        }
    }

    let status_code = resp.status().as_u16();
    if status_code == 401 || status_code == 403 {
        return make_error_entry(
            "codex",
            "CDX",
            "OpenAI Codex",
            "auth_required",
            "登录已失效，请重新授权",
        );
    }
    if !resp.status().is_success() {
        return make_error_entry(
            "codex",
            "CDX",
            "OpenAI Codex",
            "error",
            &format!("HTTP {status_code}"),
        );
    }

    let payload: Value = match resp.json().await {
        Ok(v) => v,
        Err(e) => {
            return make_error_entry(
                "codex",
                "CDX",
                "OpenAI Codex",
                "error",
                &format!("解析响应失败: {e}"),
            );
        }
    };

    let rl = payload.get("rate_limit").unwrap_or(&Value::Null);
    let mut windows = Vec::new();
    for (field, def_key, def_label) in [
        ("primary_window", "5h", "5h"),
        ("secondary_window", "weekly", "周"),
    ] {
        if let Some(w) = rl.get(field).and_then(|v| v.as_object()) {
            let secs = w
                .get("limit_window_seconds")
                .and_then(|v| v.as_i64())
                .unwrap_or(0);
            let (key, label) = if secs == 18000 {
                ("5h", "5h")
            } else if secs == 604800 {
                ("weekly", "周")
            } else {
                (def_key, def_label)
            };
            if let Some(used_pct) = w.get("used_percent").and_then(|v| v.as_f64()) {
                let reset_at = parse_reset_iso(w.get("reset_at"));
                windows.push(make_window(key, label, used_pct, reset_at, None));
            }
        }
    }

    if windows.is_empty() {
        return make_error_entry(
            "codex",
            "CDX",
            "OpenAI Codex",
            "error",
            "响应缺少限额窗口",
        );
    }

    let plan = payload
        .get("plan_type")
        .and_then(|v| v.as_str())
        .map(capitalize_first)
        .or_else(|| Some("ChatGPT".to_string()));

    finalize_entry(QuotaEntry {
        id: "codex".to_string(),
        short_tag: "CDX".to_string(),
        name: "OpenAI Codex".to_string(),
        plan,
        status: "ok".to_string(),
        message: None,
        windows,
        primary_percent: None,
        max_percent: None,
        relogin_supported: true,
    })
}

fn extract_codex_tokens(val: &Value) -> (bool, Option<String>, Option<String>, Option<String>, String) {
    let client_id = val
        .get("client_id")
        .and_then(|v| v.as_str())
        .unwrap_or(CODEX_CLIENT_ID)
        .to_string();

    if let Some(tokens) = val.get("tokens").and_then(|v| v.as_object()) {
        let at = tokens
            .get("access_token")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());
        let rt = tokens
            .get("refresh_token")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());
        let acc = tokens
            .get("account_id")
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());
        return (true, at, rt, acc, client_id);
    }

    let at = val
        .get("access_token")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let rt = val
        .get("refresh_token")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let acc = val
        .get("account_id")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    (false, at, rt, acc, client_id)
}

fn update_codex_auth_file(path: &PathBuf, auth_json: &mut Value, nested: bool, new_tok: &Value) {
    let target: Option<&mut Value> = if nested {
        auth_json.get_mut("tokens")
    } else {
        Some(&mut *auth_json)
    };
    if let Some(Value::Object(map)) = target {
        if let Some(at) = new_tok.get("access_token").and_then(|v| v.as_str()) {
            map.insert("access_token".to_string(), Value::String(at.to_string()));
        }
        if let Some(rt) = new_tok.get("refresh_token").and_then(|v| v.as_str()) {
            map.insert("refresh_token".to_string(), Value::String(rt.to_string()));
        }
        if let Some(it) = new_tok.get("id_token").and_then(|v| v.as_str()) {
            map.insert("id_token".to_string(), Value::String(it.to_string()));
        }
    }
    if let Some(root) = auth_json.as_object_mut() {
        root.insert("last_refresh".to_string(), Value::String(Utc::now().to_rfc3339()));
    }
    if let Ok(serialized) = serde_json::to_string_pretty(auth_json) {
        let tmp = path.with_extension("json.quotabar.tmp");
        if fs::write(&tmp, format!("{serialized}\n")).is_ok() {
            let _ = fs::set_permissions(&tmp, fs::Permissions::from_mode(0o600));
            let _ = fs::rename(&tmp, path);
        }
    }
}

async fn fetch_codex_usage(
    clients: &HttpClients,
    access_token: &str,
    account_id: Option<&str>,
) -> Result<reqwest::Response, String> {
    let send = |client: &reqwest::Client| {
        let mut req = client
            .get(CODEX_USAGE_URL)
            .header(AUTHORIZATION, format!("Bearer {access_token}"))
            .header(ACCEPT, "application/json")
            .header(USER_AGENT, "codex-cli/0.1");
        if let Some(acc) = account_id {
            req = req.header("ChatGPT-Account-Id", acc);
        }
        req.send()
    };

    match send(&clients.overseas).await {
        Ok(r) => Ok(r),
        Err(first_err) => {
            if clients.proxy_url.is_some() {
                send(&clients.direct)
                    .await
                    .map_err(|_| format!("网络请求失败: {first_err}"))
            } else {
                Err(format!("网络请求失败: {first_err}"))
            }
        }
    }
}

async fn refresh_codex_token(
    clients: &HttpClients,
    refresh_token: &str,
    client_id: &str,
) -> Result<Value, String> {
    let body = format!(
        "grant_type=refresh_token&refresh_token={}&client_id={}",
        percent_encode(refresh_token),
        percent_encode(client_id)
    );
    let send = |client: &reqwest::Client| {
        client
            .post(CODEX_TOKEN_URL)
            .header(CONTENT_TYPE, "application/x-www-form-urlencoded")
            .header(ACCEPT, "application/json")
            .header(USER_AGENT, "codex-cli/0.1")
            .body(body.clone())
            .send()
    };

    let resp = match send(&clients.overseas).await {
        Ok(r) => r,
        Err(_) => send(&clients.direct)
            .await
            .map_err(|e| format!("Codex 续期失败: {e}"))?,
    };

    if !resp.status().is_success() {
        return Err(format!("Codex 续期失败 (HTTP {})", resp.status().as_u16()));
    }
    resp.json::<Value>()
        .await
        .map_err(|e| format!("解析续期响应失败: {e}"))
}

async fn collect_opencode(clients: &HttpClients) -> QuotaEntry {
    let db_path = PathBuf::from(home_dir()).join(".local/share/opencode/opencode.db");
    if !db_path.exists() && resolve_cli_bin("opencode").is_none() {
        return make_error_entry("opencode", "OPC", "OpenCode Go", "not_installed", "未安装 OpenCode");
    }
    let cred = read_opencode_credential(&db_path);

    let (row_id, mut cred_val) = match cred {
        Ok(Some(c)) => c,
        Ok(None) => {
            return make_error_entry(
                "opencode",
                "OPC",
                "OpenCode Go",
                "auth_required",
                "未找到 OpenCode 活跃凭据",
            );
        }
        Err(msg) => {
            return make_error_entry("opencode", "OPC", "OpenCode Go", "error", &msg);
        }
    };

    let mut access = cred_val
        .get("access")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let refresh = cred_val
        .get("refresh")
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());
    let server = cred_val
        .pointer("/metadata/server")
        .or_else(|| cred_val.get("server"))
        .and_then(|v| v.as_str())
        .unwrap_or(OPENCODE_DEFAULT_SERVER)
        .trim_end_matches('/')
        .to_string();
    let org_id = cred_val
        .pointer("/metadata/orgID")
        .or_else(|| cred_val.pointer("/metadata/org_id"))
        .or_else(|| cred_val.get("orgID"))
        .and_then(|v| v.as_str())
        .map(|s| s.to_string());

    if access.is_empty() {
        return make_error_entry(
            "opencode",
            "OPC",
            "OpenCode Go",
            "auth_required",
            "OpenCode 凭据缺少 access token",
        );
    }

    let origin = origin_of_url(&server).unwrap_or_else(|| "https://opencode.ai".to_string());
    let usage_url = format!("{origin}/zen/go/v1/usage");

    let mut resp = match fetch_opencode_usage(clients, &usage_url, &access, org_id.as_deref()).await {
        Ok(r) => r,
        Err(msg) => return make_error_entry("opencode", "OPC", "OpenCode Go", "error", &msg),
    };

    if resp.status().as_u16() == 401 {
        // First check if another OpenCode process already rotated token in SQLite
        if let Ok(Some((_, latest_val))) = read_opencode_credential(&db_path) {
            let latest_access = latest_val
                .get("access")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string();
            if !latest_access.is_empty() && latest_access != access {
                access = latest_access;
                if let Ok(r) =
                    fetch_opencode_usage(clients, &usage_url, &access, org_id.as_deref()).await
                {
                    resp = r;
                }
            }
        }
    }

    if resp.status().as_u16() == 401 {
        if let Some(ref rt) = refresh {
            let refresh_url = format!("{server}/auth/device/token");
            match refresh_opencode_token(clients, &refresh_url, rt).await {
                Ok(new_tok) => {
                    if let Some(new_at) = new_tok.get("access_token").and_then(|v| v.as_str()) {
                        access = new_at.to_string();
                        update_opencode_credential(&db_path, &row_id, &mut cred_val, &new_tok);
                        if let Ok(r) =
                            fetch_opencode_usage(clients, &usage_url, &access, org_id.as_deref())
                                .await
                        {
                            resp = r;
                        }
                    }
                }
                Err(msg) => {
                    return make_error_entry(
                        "opencode",
                        "OPC",
                        "OpenCode Go",
                        "auth_required",
                        &msg,
                    );
                }
            }
        }
    }

    let status_code = resp.status().as_u16();
    if status_code == 401 || status_code == 403 {
        return make_error_entry(
            "opencode",
            "OPC",
            "OpenCode Go",
            "auth_required",
            if status_code == 403 {
                "订阅无效或已到期"
            } else {
                "登录已失效，请重新授权"
            },
        );
    }
    if !resp.status().is_success() {
        return make_error_entry(
            "opencode",
            "OPC",
            "OpenCode Go",
            "error",
            &format!("HTTP {status_code}"),
        );
    }

    let payload: Value = match resp.json().await {
        Ok(v) => v,
        Err(e) => {
            return make_error_entry(
                "opencode",
                "OPC",
                "OpenCode Go",
                "error",
                &format!("解析响应失败: {e}"),
            );
        }
    };

    let Some(u) = payload.get("usage").and_then(|v| v.as_object()) else {
        return make_error_entry(
            "opencode",
            "OPC",
            "OpenCode Go",
            "error",
            "响应缺少 usage 字段",
        );
    };

    let mut windows = Vec::new();
    if let Some(r) = u.get("rolling").and_then(|v| v.as_object()) {
        if let Some(pct) = r.get("percent").and_then(|v| v.as_f64()) {
            let reset_at = parse_reset_iso(r.get("resetsAt"));
            windows.push(make_window("5h", "5h", pct, reset_at, None));
        }
    }
    let has_weekly = u.get("weekly").and_then(|v| v.as_object()).is_some();
    if let Some(w) = u.get("weekly").and_then(|v| v.as_object()) {
        if let Some(pct) = w.get("percent").and_then(|v| v.as_f64()) {
            let reset_at = parse_reset_iso(w.get("resetsAt"));
            windows.push(make_window("weekly", "周", pct, reset_at, None));
        }
    }
    if let Some(m) = u.get("monthly").and_then(|v| v.as_object()) {
        if let Some(pct) = m.get("percent").and_then(|v| v.as_f64()) {
            if !has_weekly || pct > 0.0 {
                let reset_at = parse_reset_iso(m.get("resetsAt"));
                windows.push(make_window("monthly", "月", pct, reset_at, None));
            }
        }
    }

    finalize_entry(QuotaEntry {
        id: "opencode".to_string(),
        short_tag: "OPC".to_string(),
        name: "OpenCode Go".to_string(),
        plan: Some("Go".to_string()),
        status: "ok".to_string(),
        message: None,
        windows,
        primary_percent: None,
        max_percent: None,
        relogin_supported: true,
    })
}

fn origin_of_url(url: &str) -> Option<String> {
    let scheme_end = url.find("://")?;
    let rest = &url[scheme_end + 3..];
    let host_end = rest.find('/').unwrap_or(rest.len());
    Some(format!("{}{}", &url[..scheme_end + 3], &rest[..host_end]))
}

fn read_opencode_credential(db_path: &PathBuf) -> Result<Option<(String, Value)>, String> {
    if !db_path.exists() {
        return Ok(None);
    }
    let conn = Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )
    .map_err(|e| format!("打开 opencode.db 失败: {e}"))?;
    let _ = conn.busy_timeout(Duration::from_millis(2000));

    let mut stmt = conn
        .prepare(
            "SELECT id, value FROM credential WHERE integration_id = 'opencode' AND active = 1 ORDER BY time_updated DESC LIMIT 1",
        )
        .map_err(|e| format!("查询 credential 失败: {e}"))?;

    let mut rows = stmt.query([]).map_err(|e| format!("读取 credential 失败: {e}"))?;
    if let Some(row) = rows.next().map_err(|e| e.to_string())? {
        let id: String = row.get(0).map_err(|e| e.to_string())?;
        let val_str: String = row.get(1).map_err(|e| e.to_string())?;
        let parsed: Value = serde_json::from_str(&val_str).map_err(|e| e.to_string())?;
        return Ok(Some((id, parsed)));
    }
    Ok(None)
}

fn update_opencode_credential(db_path: &PathBuf, row_id: &str, cred_val: &mut Value, new_tok: &Value) {
    if let Some(obj) = cred_val.as_object_mut() {
        if let Some(at) = new_tok.get("access_token").and_then(|v| v.as_str()) {
            obj.insert("access".to_string(), Value::String(at.to_string()));
        }
        if let Some(rt) = new_tok.get("refresh_token").and_then(|v| v.as_str()) {
            obj.insert("refresh".to_string(), Value::String(rt.to_string()));
        }
        if let Some(exp_in) = new_tok.get("expires_in").and_then(|v| v.as_i64()) {
            let exp_ms = Utc::now().timestamp_millis() + exp_in * 1000;
            obj.insert("expires".to_string(), Value::Number(exp_ms.into()));
        }
    }
    let Ok(serialized) = serde_json::to_string(cred_val) else {
        return;
    };
    let Ok(conn) = Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) else {
        return;
    };
    let _ = conn.busy_timeout(Duration::from_millis(2000));
    let now_ms = Utc::now().timestamp_millis();
    let _ = conn.execute(
        "UPDATE credential SET value = ?1, time_updated = ?2 WHERE id = ?3",
        params![serialized, now_ms, row_id],
    );
}

async fn fetch_opencode_usage(
    clients: &HttpClients,
    url: &str,
    access: &str,
    org_id: Option<&str>,
) -> Result<reqwest::Response, String> {
    let send = |client: &reqwest::Client| {
        let mut req = client
            .get(url)
            .header(AUTHORIZATION, format!("Bearer {access}"))
            .header(ACCEPT, "application/json")
            .header(USER_AGENT, "QuotaBar/0.1");
        if let Some(org) = org_id {
            req = req.header("x-opencode-org-id", org);
        }
        req.send()
    };

    match send(&clients.direct).await {
        Ok(r) => Ok(r),
        Err(first_err) => {
            if clients.proxy_url.is_some() {
                send(&clients.overseas)
                    .await
                    .map_err(|_| format!("网络请求失败: {first_err}"))
            } else {
                Err(format!("网络请求失败: {first_err}"))
            }
        }
    }
}

async fn refresh_opencode_token(
    clients: &HttpClients,
    refresh_url: &str,
    refresh_token: &str,
) -> Result<Value, String> {
    let body = format!(
        "grant_type=refresh_token&refresh_token={}&client_id={}",
        percent_encode(refresh_token),
        percent_encode(OPENCODE_CLIENT_ID)
    );
    let send = |client: &reqwest::Client| {
        client
            .post(refresh_url)
            .header(CONTENT_TYPE, "application/x-www-form-urlencoded")
            .header(ACCEPT, "application/json")
            .body(body.clone())
            .send()
    };

    let resp = match send(&clients.direct).await {
        Ok(r) => r,
        Err(_) => send(&clients.overseas)
            .await
            .map_err(|e| format!("OpenCode 续期失败: {e}"))?,
    };
    if !resp.status().is_success() {
        return Err(format!("OpenCode 续期失败 (HTTP {})", resp.status().as_u16()));
    }
    resp.json::<Value>()
        .await
        .map_err(|e| format!("解析续期响应失败: {e}"))
}

async fn collect_ark(clients: &HttpClients) -> QuotaEntry {
    let Some(ark_path) = resolve_cli_bin("arkcli") else {
        return make_error_entry("ark", "ARK", "火山方舟", "not_installed", "未安装 arkcli");
    };
    let ark_bin = ark_path.to_string_lossy().to_string();
    let res = run_cli(
        &ark_bin,
        &["usage", "plan", "--format", "json"],
        false,
        clients.proxy_url.as_deref(),
        &[("ARKCLI_NO_UPDATE_NOTIFIER", "1"), ("ARKCLI_NO_TUI", "1")],
        20,
    )
    .await;

    let (ok, stdout, stderr, code) = match res {
        Ok(v) => v,
        Err(msg) => return make_error_entry("ark", "ARK", "火山方舟", "error", &msg),
    };

    if !ok {
        let combined = format!("{stderr} {stdout}");
        let st = if looks_like_auth_err(&combined) {
            "auth_required"
        } else {
            "error"
        };
        let msg = if st == "auth_required" {
            "登录已失效，请重新授权".to_string()
        } else if !combined.trim().is_empty() {
            combined
        } else {
            format!("arkcli 退出码 {:?}", code)
        };
        return make_error_entry("ark", "ARK", "火山方舟", st, &msg);
    }

    let data = match extract_json_object(&stdout) {
        Ok(d) => d,
        Err(msg) => return make_error_entry("ark", "ARK", "火山方舟", "error", &msg),
    };

    let items = data
        .get("items")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default();

    let active: Vec<&Value> = items
        .iter()
        .filter(|it| {
            it.get("subscribed").and_then(|v| v.as_bool()) == Some(true)
                && it
                    .get("periods")
                    .and_then(|v| v.as_array())
                    .map(|a| !a.is_empty())
                    .unwrap_or(false)
        })
        .collect();

    if active.is_empty() {
        let err_msg = items
            .iter()
            .find_map(|it| it.get("error").and_then(|v| v.as_str()))
            .unwrap_or("未检测到有效订阅");
        let st = if looks_like_auth_err(err_msg) {
            "auth_required"
        } else {
            "error"
        };
        return make_error_entry("ark", "ARK", "火山方舟", st, err_msg);
    }

    let primary = active[0];
    let prod = primary.get("product").and_then(|v| v.as_str()).unwrap_or("agent-plan");
    let tier = primary.get("tier").and_then(|v| v.as_str()).unwrap_or("");
    let plan = if !tier.is_empty() {
        let base = if prod.contains("coding") { "Coding" } else { "Agent" };
        Some(format!("{base} {}", capitalize_first(tier)))
    } else {
        Some(prod.to_string())
    };

    let mut windows = Vec::new();
    if let Some(periods) = primary.get("periods").and_then(|v| v.as_array()) {
        for p in periods {
            let lbl_raw = p.get("label").and_then(|v| v.as_str()).unwrap_or("");
            let (key, label) = match lbl_raw {
                "5h" | "session" => ("5h", "5h"),
                "weekly" => ("weekly", "周"),
                "monthly" => ("monthly", "月"),
                _ => continue,
            };
            let Some(pct) = p.get("percent").and_then(|v| v.as_f64()) else {
                continue;
            };
            let reset_at = parse_reset_iso(p.get("reset_at"));
            let detail = match (
                p.get("used").and_then(|v| v.as_f64()),
                p.get("total").and_then(|v| v.as_f64()),
            ) {
                (Some(used), Some(total)) => Some(format!(
                    "{} / {} AFP",
                    format_number_compact(used),
                    format_number_compact(total)
                )),
                _ => None,
            };
            windows.push(make_window(key, label, pct, reset_at, detail));
        }
    }

    finalize_entry(QuotaEntry {
        id: "ark".to_string(),
        short_tag: "ARK".to_string(),
        name: "火山方舟".to_string(),
        plan,
        status: "ok".to_string(),
        message: None,
        windows,
        primary_percent: None,
        max_percent: None,
        relogin_supported: true,
    })
}

async fn collect_bailian(clients: &HttpClients) -> QuotaEntry {
    let Some(bl_path) = resolve_cli_bin("bl") else {
        return make_error_entry("bailian", "BLN", "阿里云百炼", "not_installed", "未安装 bl");
    };
    let bl_bin = bl_path.to_string_lossy().to_string();
    let extra = [
        ("BAILIAN_CALLER_TYPE", "script"),
        ("BAILIAN_CALLER_NAME", "quotabar"),
    ];

    let (tp_res, cp_res) = tokio::join!(
        run_cli(
            &bl_bin,
            &["usage", "token-plan", "--output", "json"],
            false,
            clients.proxy_url.as_deref(),
            &extra,
            20,
        ),
        run_cli(
            &bl_bin,
            &["usage", "coding-plan", "--output", "json"],
            false,
            clients.proxy_url.as_deref(),
            &extra,
            20,
        ),
    );

    let mut windows = Vec::new();
    let mut plan_names = Vec::new();
    let mut saw_auth = false;
    let mut last_err: Option<String> = None;

    for (title, res) in [("Token Plan", tp_res), ("Coding Plan", cp_res)] {
        let (ok, stdout, stderr, code) = match res {
            Ok(v) => v,
            Err(msg) => {
                last_err = Some(msg);
                continue;
            }
        };
        if !ok {
            let combined = format!("{stderr} {stdout}");
            if code == Some(3) || looks_like_auth_err(&combined) {
                saw_auth = true;
            }
            last_err = Some(if !combined.trim().is_empty() {
                combined
            } else {
                format!("bl 退出码 {:?}", code)
            });
            continue;
        }
        // Strictly parse stdout ONLY (bl writes JSON update warnings to stderr!)
        match extract_json_object(&stdout) {
            Ok(data) => {
                let extracted = extract_bailian_windows(&data);
                if !extracted.is_empty() {
                    plan_names.push(title);
                    // Avoid duplicate window keys if both plans exist; prefer first plan's windows
                    for w in extracted {
                        if !windows.iter().any(|existing: &QuotaWindow| existing.key == w.key) {
                            windows.push(w);
                        }
                    }
                }
            }
            Err(msg) => {
                last_err = Some(msg);
            }
        }
    }

    if windows.is_empty() {
        let st = if saw_auth { "auth_required" } else { "error" };
        let msg = if saw_auth {
            "登录已失效，请重新授权"
        } else {
            last_err.as_deref().unwrap_or("未检测到有效百炼套餐")
        };
        return make_error_entry("bailian", "BLN", "阿里云百炼", st, msg);
    }

    finalize_entry(QuotaEntry {
        id: "bailian".to_string(),
        short_tag: "BLN".to_string(),
        name: "阿里云百炼".to_string(),
        plan: Some(plan_names.join(" + ")),
        status: "ok".to_string(),
        message: None,
        windows,
        primary_percent: None,
        max_percent: None,
        relogin_supported: true,
    })
}

fn normalize_fraction_or_pct(val: f64) -> f64 {
    if val <= 1.0001 {
        val * 100.0
    } else {
        val
    }
}

fn extract_bailian_windows(obj: &Value) -> Vec<QuotaWindow> {
    let mut windows = Vec::new();
    let get_f = |keys: &[&str]| -> Option<f64> {
        for k in keys {
            if let Some(n) = obj.get(*k).and_then(|v| v.as_f64()) {
                return Some(normalize_fraction_or_pct(n));
            }
        }
        None
    };
    let get_reset = |keys: &[&str]| -> Option<String> {
        for k in keys {
            if let Some(v) = obj.get(*k) {
                if let Some(iso) = parse_reset_iso(Some(v)) {
                    return Some(iso);
                }
            }
        }
        None
    };

    if let Some(pct) = get_f(&["per5HourPercentage", "per5HoursPercentage"]) {
        let r = get_reset(&["per5HourResetTime", "per5HoursResetTime"]);
        windows.push(make_window("5h", "5h", pct, r, None));
    }
    if let Some(pct) = get_f(&["per1WeekPercentage", "perWeeklyPercentage", "perWeekPercentage"]) {
        let r = get_reset(&["per1WeekResetTime", "perWeeklyResetTime", "perWeekResetTime"]);
        windows.push(make_window("weekly", "周", pct, r, None));
    }
    if let Some(pct) = get_f(&["per1MonthPercentage", "perMonthlyPercentage", "perMonthPercentage"]) {
        let r = get_reset(&["per1MonthResetTime", "perMonthlyResetTime", "perMonthResetTime"]);
        windows.push(make_window("monthly", "月", pct, r, None));
    }
    windows
}

fn capitalize_first(s: &str) -> String {
    let mut c = s.chars();
    match c.next() {
        None => String::new(),
        Some(f) => f.to_uppercase().collect::<String>() + c.as_str(),
    }
}
