use crate::models::{
    AgentUsageRow, DailyAgentBreakdown, DailyUsageBar, LocalStats, ModelUsageRow,
};
use crate::proxy::home_dir;
use chrono::{DateTime, Duration as ChronoDuration, Local, NaiveTime, TimeZone, Timelike};
use rusqlite::{params, Connection, OpenFlags};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

#[derive(Default)]
struct ModelAccum {
    input: u64,
    cache: u64,
    output: u64,
}

#[derive(Default)]
struct DayAgentAccum {
    input: u64,
    cache: u64,
    output: u64,
    sessions: HashSet<String>,
    models: HashMap<String, ModelAccum>,
}

impl DayAgentAccum {
    fn total(&self) -> u64 {
        self.input + self.cache + self.output
    }

    fn cache_hit(&self) -> f64 {
        let denom = self.input + self.cache;
        if denom == 0 {
            0.0
        } else {
            ((self.cache as f64 / denom as f64) * 1000.0).round() / 10.0
        }
    }
}

fn build_model_rows(acc: &DayAgentAccum) -> Vec<ModelUsageRow> {
    let t = acc.total();
    let mut mrows: Vec<ModelUsageRow> = acc
        .models
        .iter()
        .map(|(m, ma)| {
            let mt = ma.input + ma.cache + ma.output;
            let share = if t > 0 {
                ((mt as f64 / t as f64) * 1000.0).round() / 10.0
            } else {
                0.0
            };
            ModelUsageRow {
                model: m.clone(),
                total_tokens: mt,
                input_tokens: ma.input,
                cache_tokens: ma.cache,
                output_tokens: ma.output,
                share_percent: share,
            }
        })
        .collect();
    mrows.sort_by(|a, b| b.total_tokens.cmp(&a.total_tokens));
    mrows.truncate(6);
    mrows
}

pub fn collect_local_stats() -> LocalStats {
    let now = Local::now();
    let today = now.date_naive();
    let start_day = today - ChronoDuration::days(6);
    let cutoff_naive = start_day.and_time(NaiveTime::from_hms_opt(0, 0, 0).unwrap());
    let cutoff_local = Local
        .from_local_datetime(&cutoff_naive)
        .earliest()
        .unwrap_or(now - ChronoDuration::days(7));
    let cutoff_ts_ms = cutoff_local.timestamp_millis();
    let cutoff_sys = SystemTime::now()
        .checked_sub(Duration::from_secs(8 * 86_400))
        .unwrap_or(SystemTime::UNIX_EPOCH);

    let date_keys: Vec<String> = (0..=6)
        .map(|i| (start_day + ChronoDuration::days(i)).format("%Y-%m-%d").to_string())
        .collect();
    let today_key = date_keys[6].clone();

    // bucket_id -> (display_name, date_key -> DayAgentAccum)
    let mut buckets: HashMap<String, (String, HashMap<String, DayAgentAccum>)> = HashMap::new();
    let baseline = [
        ("antigravity", "Antigravity"),
        ("opencode", "OpenCode"),
        ("codex", "Codex"),
    ];
    for (id, name) in baseline {
        buckets.insert(id.to_string(), (name.to_string(), HashMap::new()));
    }

    {
        let (_, agy_days) = buckets
            .entry("antigravity".to_string())
            .or_insert_with(|| ("Antigravity".to_string(), HashMap::new()));
        scan_antigravity(agy_days, &date_keys[0], cutoff_sys);
    }
    scan_opencode(&mut buckets, &date_keys[0], cutoff_ts_ms);
    {
        let (_, cx_days) = buckets
            .entry("codex".to_string())
            .or_insert_with(|| ("Codex".to_string(), HashMap::new()));
        scan_codex(cx_days, &date_keys[0], cutoff_sys);
    }

    let secs_today = (now.hour() * 3600 + now.minute() * 60 + now.second()) as f64;
    let day_frac = (secs_today / 86_400.0).clamp(0.05, 1.0);

    let canonical_order = [
        "antigravity",
        "opencode",
        "ark",
        "bailian",
        "local",
        "anthropic",
        "openai",
        "deepseek",
        "openrouter",
        "codex",
    ];
    let baseline_set: HashSet<&str> = baseline.iter().map(|(id, _)| *id).collect();
    let canonical_set: HashSet<&str> = canonical_order.iter().copied().collect();

    let week_total = |map: &HashMap<String, DayAgentAccum>| -> u64 {
        date_keys
            .iter()
            .filter_map(|dk| map.get(dk))
            .map(|a| a.total())
            .sum()
    };

    let mut active_agents: Vec<(String, String)> = Vec::new();
    for id in canonical_order {
        if let Some((name, map)) = buckets.get(id) {
            if baseline_set.contains(id) || week_total(map) > 0 {
                active_agents.push((id.to_string(), name.clone()));
            }
        }
    }

    let mut custom_agents: Vec<(String, String, u64)> = buckets
        .iter()
        .filter(|(id, _)| !canonical_set.contains(id.as_str()))
        .filter_map(|(id, (name, map))| {
            let total = week_total(map);
            if total > 0 {
                Some((id.clone(), name.clone(), total))
            } else {
                None
            }
        })
        .collect();
    custom_agents.sort_by(|a, b| b.2.cmp(&a.2).then_with(|| a.0.cmp(&b.0)));
    for (id, name, _) in custom_agents {
        active_agents.push((id, name));
    }

    let mut today_agents = Vec::new();
    let mut today_input = 0u64;
    let mut today_cache = 0u64;
    let mut today_output = 0u64;
    let mut today_sessions = 0usize;

    for (id, name) in &active_agents {
        let Some((_, map)) = buckets.get(id) else {
            continue;
        };
        let mut active_sum = 0u64;
        let mut active_days = 0u64;
        for dk in &date_keys[..6] {
            if let Some(acc) = map.get(dk) {
                let t = acc.total();
                if t > 0 {
                    active_sum += t;
                    active_days += 1;
                }
            }
        }
        let avg_daily = if active_days > 0 {
            active_sum as f64 / active_days as f64
        } else {
            0.0
        };

        let acc = map.get(&today_key);
        let (input, cache, output, sessions, cache_hit, total, pace, models) = match acc {
            Some(a) => {
                let t = a.total();
                let pace = if t > 0 && avg_daily > 0.0 {
                    let mult = (t as f64 / day_frac) / avg_daily;
                    Some((mult * 10.0).round() / 10.0)
                } else {
                    None
                };
                let mrows = build_model_rows(a);
                (
                    a.input,
                    a.cache,
                    a.output,
                    a.sessions.len(),
                    a.cache_hit(),
                    t,
                    pace,
                    mrows,
                )
            }
            None => (0, 0, 0, 0, 0.0, 0, None, Vec::new()),
        };

        today_input += input;
        today_cache += cache;
        today_output += output;
        today_sessions += sessions;

        today_agents.push(AgentUsageRow {
            id: id.to_string(),
            name: name.to_string(),
            total_tokens: total,
            input_tokens: input,
            cache_tokens: cache,
            output_tokens: output,
            cache_hit_percent: cache_hit,
            sessions,
            pace_multiplier: pace,
            models,
        });
    }

    let today_total_tokens = today_input + today_cache + today_output;
    let today_cache_hit_percent = if today_input + today_cache > 0 {
        ((today_cache as f64 / (today_input + today_cache) as f64) * 1000.0).round() / 10.0
    } else {
        0.0
    };

    let mut days = Vec::with_capacity(7);
    for dk in &date_keys {
        let mut d_in = 0u64;
        let mut d_cache = 0u64;
        let mut d_out = 0u64;
        let mut d_sess = 0usize;
        let mut breakdowns = Vec::new();

        for (id, name) in &active_agents {
            if let Some((_, map)) = buckets.get(id) {
                if let Some(a) = map.get(dk) {
                    let t = a.total();
                    d_in += a.input;
                    d_cache += a.cache;
                    d_out += a.output;
                    d_sess += a.sessions.len();
                    if t > 0 {
                        breakdowns.push(DailyAgentBreakdown {
                            id: id.clone(),
                            name: name.clone(),
                            total_tokens: t,
                            input_tokens: Some(a.input),
                            cache_tokens: Some(a.cache),
                            output_tokens: Some(a.output),
                            cache_hit_percent: Some(a.cache_hit()),
                            sessions: Some(a.sessions.len()),
                            models: build_model_rows(a),
                        });
                    }
                }
            }
        }
        breakdowns.sort_by(|a, b| b.total_tokens.cmp(&a.total_tokens));
        let d_tot = d_in + d_cache + d_out;
        let d_hit = if d_in + d_cache > 0 {
            ((d_cache as f64 / (d_in + d_cache) as f64) * 1000.0).round() / 10.0
        } else {
            0.0
        };
        let label = dk.get(5..10).unwrap_or(dk).to_string();
        days.push(DailyUsageBar {
            date_key: dk.clone(),
            label,
            total_tokens: d_tot,
            input_tokens: d_in,
            cache_tokens: d_cache,
            output_tokens: d_out,
            cache_hit_percent: d_hit,
            sessions: d_sess,
            agents: breakdowns,
        });
    }

    LocalStats {
        today_total_tokens,
        today_cache_hit_percent,
        today_sessions,
        today_agents,
        days,
    }
}

fn scan_antigravity(
    out: &mut HashMap<String, DayAgentAccum>,
    min_date: &str,
    cutoff_sys: SystemTime,
) {
    let home = home_dir();
    let bases = [
        PathBuf::from(&home).join(".gemini/antigravity/brain"),
        PathBuf::from(&home).join(".gemini/antigravity-cli/brain"),
    ];

    for base in bases {
        let Ok(entries) = fs::read_dir(&base) else {
            continue;
        };
        for entry in entries.flatten() {
            let sid = entry.file_name().to_string_lossy().to_string();
            let tf = entry.path().join(".system_generated/logs/transcript.jsonl");
            let Ok(meta) = fs::metadata(&tf) else {
                continue;
            };
            if let Ok(mtime) = meta.modified() {
                if mtime < cutoff_sys {
                    continue;
                }
            }
            let Ok(file) = File::open(&tf) else {
                continue;
            };
            let reader = BufReader::with_capacity(64 * 1024, file);
            for line_res in reader.lines() {
                let Ok(line) = line_res else {
                    continue;
                };
                if !line.contains("\"PLANNER_RESPONSE\"") {
                    continue;
                }
                let Ok(obj) = serde_json::from_str::<Value>(&line) else {
                    continue;
                };
                if obj.get("type").and_then(|v| v.as_str()) != Some("PLANNER_RESPONSE") {
                    continue;
                }
                let Some(ca) = obj.get("created_at").and_then(|v| v.as_str()) else {
                    continue;
                };
                let Ok(dt) = DateTime::parse_from_rfc3339(ca) else {
                    continue;
                };
                let dk = dt.with_timezone(&Local).format("%Y-%m-%d").to_string();
                if dk.as_str() < min_date {
                    continue;
                }
                let inp = obj.get("input_tokens").and_then(|v| v.as_u64()).unwrap_or(0);
                let cache = obj
                    .get("cache_read_tokens")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0);
                let out_t = obj
                    .get("output_tokens")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0);
                if inp + cache + out_t == 0 {
                    continue;
                }
                let model = obj
                    .get("model")
                    .and_then(|v| v.as_str())
                    .map(pretty_model_name)
                    .unwrap_or_else(|| "Gemini".to_string());

                let acc = out.entry(dk).or_default();
                acc.input += inp;
                acc.cache += cache;
                acc.output += out_t;
                acc.sessions.insert(sid.clone());
                let m = acc.models.entry(model).or_default();
                m.input += inp;
                m.cache += cache;
                m.output += out_t;
            }
        }
    }
}

#[derive(Debug, Clone, Default)]
struct OpenCodeProviderConfig {
    base_url: Option<String>,
    name: Option<String>,
}

fn strip_jsonc_comments(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let chars: Vec<char> = input.chars().collect();
    let n = chars.len();
    let mut i = 0;
    let mut in_str = false;
    let mut escape = false;

    while i < n {
        let c = chars[i];
        if in_str {
            out.push(c);
            if escape {
                escape = false;
            } else if c == '\\' {
                escape = true;
            } else if c == '"' {
                in_str = false;
            }
            i += 1;
            continue;
        }

        if c == '"' {
            in_str = true;
            out.push(c);
            i += 1;
            continue;
        }

        if c == '/' && i + 1 < n {
            if chars[i + 1] == '/' {
                i += 2;
                while i < n && chars[i] != '\n' {
                    i += 1;
                }
                continue;
            }
            if chars[i + 1] == '*' {
                i += 2;
                while i + 1 < n && !(chars[i] == '*' && chars[i + 1] == '/') {
                    if chars[i] == '\n' {
                        out.push('\n');
                    }
                    i += 1;
                }
                i = (i + 2).min(n);
                continue;
            }
        }

        out.push(c);
        i += 1;
    }
    out
}

fn opencode_config_base_dir() -> PathBuf {
    if let Ok(xdg) = std::env::var("XDG_CONFIG_HOME") {
        let trimmed = xdg.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed).join("opencode");
        }
    }
    PathBuf::from(home_dir()).join(".config/opencode")
}

fn opencode_db_path() -> PathBuf {
    if let Ok(xdg) = std::env::var("XDG_DATA_HOME") {
        let trimmed = xdg.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed).join("opencode/opencode.db");
        }
    }
    PathBuf::from(home_dir()).join(".local/share/opencode/opencode.db")
}

fn load_opencode_provider_configs() -> HashMap<String, OpenCodeProviderConfig> {
    let dir = opencode_config_base_dir();
    let json_path = dir.join("opencode.json");
    let jsonc_path = dir.join("opencode.jsonc");
    let cfg_path = if json_path.exists() {
        json_path
    } else if jsonc_path.exists() {
        jsonc_path
    } else {
        return HashMap::new();
    };
    load_opencode_provider_configs_from_path(&cfg_path)
}

fn load_opencode_provider_configs_from_path(
    cfg_path: &Path,
) -> HashMap<String, OpenCodeProviderConfig> {
    let mut map = HashMap::new();
    let Ok(raw) = fs::read_to_string(cfg_path) else {
        return map;
    };
    let cleaned = strip_jsonc_comments(&raw);
    let Ok(root) = serde_json::from_str::<Value>(&cleaned) else {
        return map;
    };
    let Some(providers) = root.get("provider").and_then(|v| v.as_object()) else {
        return map;
    };

    for (id, entry) in providers {
        let base_url = entry
            .pointer("/options/baseURL")
            .or_else(|| entry.pointer("/options/baseUrl"))
            .or_else(|| entry.get("baseURL"))
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let name = entry
            .get("name")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty());
        let cfg = OpenCodeProviderConfig { base_url, name };
        let lower = id.to_lowercase();
        map.entry(lower).or_insert_with(|| cfg.clone());
        map.insert(id.clone(), cfg);
    }
    map
}

fn extract_url_host(url_lower: &str) -> String {
    let without_scheme = url_lower
        .split_once("://")
        .map(|(_, rest)| rest)
        .unwrap_or(url_lower);
    let authority = without_scheme
        .split(|c| c == '/' || c == '?' || c == '#')
        .next()
        .unwrap_or("");
    let host_port = authority
        .rsplit_once('@')
        .map(|(_, hp)| hp)
        .unwrap_or(authority);
    if let Some(after_open) = host_port.strip_prefix('[') {
        return after_open
            .split_once(']')
            .map(|(ip, _)| ip)
            .unwrap_or(after_open)
            .to_string();
    }
    host_port
        .split_once(':')
        .map(|(h, _)| h)
        .unwrap_or(host_port)
        .to_string()
}

fn is_local_host(host: &str) -> bool {
    host == "localhost"
        || host == "127.0.0.1"
        || host == "::1"
        || host == "0.0.0.0"
        || host.starts_with("127.")
        || host.ends_with(".local")
}

fn sanitize_provider_slug(raw: &str) -> String {
    let mut slug = String::new();
    let mut prev_underscore = false;
    for ch in raw.to_lowercase().chars() {
        if ch.is_ascii_alphanumeric() {
            slug.push(ch);
            prev_underscore = false;
        } else if !prev_underscore && !slug.is_empty() {
            slug.push('_');
            prev_underscore = true;
        }
    }
    let trimmed = slug.trim_matches('_').to_string();
    if trimmed.is_empty() {
        "custom".to_string()
    } else {
        trimmed
    }
}

fn classify_opencode_provider(
    provider_id: Option<&str>,
    cfg_map: &HashMap<String, OpenCodeProviderConfig>,
) -> (String, String) {
    let pid_trimmed = provider_id.map(str::trim).filter(|s| !s.is_empty());
    let cfg = pid_trimmed.and_then(|pid| {
        cfg_map
            .get(pid)
            .or_else(|| cfg_map.get(&pid.to_lowercase()))
    });

    // Priority 1: baseURL domain mapping (avoids hardcoding arbitrary user provider IDs)
    if let Some(url) = cfg.and_then(|c| c.base_url.as_deref()) {
        let url_lower = url.to_lowercase();
        let host = extract_url_host(&url_lower);
        if url_lower.contains("aliyuncs.com") || url_lower.contains("dashscope") {
            return ("bailian".to_string(), "阿里云百炼".to_string());
        }
        if url_lower.contains("volces.com") || url_lower.contains("volcengine") {
            return ("ark".to_string(), "火山方舟".to_string());
        }
        if is_local_host(&host) {
            return ("local".to_string(), "本地模型".to_string());
        }
        if url_lower.contains("opencode.ai") {
            return ("opencode".to_string(), "OpenCode".to_string());
        }
        if url_lower.contains("googleapis.com") {
            return ("antigravity".to_string(), "Antigravity".to_string());
        }
        if url_lower.contains("anthropic.com") {
            return ("anthropic".to_string(), "Anthropic".to_string());
        }
        if url_lower.contains("openai.com") || url_lower.contains("chatgpt.com") {
            return ("openai".to_string(), "OpenAI".to_string());
        }
        if url_lower.contains("deepseek.com") {
            return ("deepseek".to_string(), "DeepSeek".to_string());
        }
        if url_lower.contains("openrouter.ai") {
            return ("openrouter".to_string(), "OpenRouter".to_string());
        }
    }

    // Priority 2: provider_id fallback (built-in providers or absent config)
    let Some(raw_pid) = pid_trimmed else {
        return ("opencode".to_string(), "OpenCode".to_string());
    };
    let pid_lower = raw_pid.to_lowercase();
    if matches!(
        pid_lower.as_str(),
        "bailian" | "bailian-cli" | "dashscope" | "aliyun"
    ) || pid_lower.contains("bailian")
        || pid_lower.contains("dashscope")
        || pid_lower.contains("aliyun")
    {
        return ("bailian".to_string(), "阿里云百炼".to_string());
    }
    if matches!(
        pid_lower.as_str(),
        "ark" | "agent-plan" | "volcengine" | "volces"
    ) || pid_lower.contains("volc")
        || pid_lower.contains("doubao")
        || pid_lower.contains("agent-plan")
    {
        return ("ark".to_string(), "火山方舟".to_string());
    }
    if matches!(
        pid_lower.as_str(),
        "ollama"
            | "omlx"
            | "lmstudio"
            | "lm-studio"
            | "vllm"
            | "llamacpp"
            | "llama.cpp"
            | "mlx"
            | "local"
            | "localai"
    ) {
        return ("local".to_string(), "本地模型".to_string());
    }
    if matches!(
        pid_lower.as_str(),
        "opencode" | "opencode-go" | "opencode-zen"
    ) || pid_lower.starts_with("opencode-")
    {
        return ("opencode".to_string(), "OpenCode".to_string());
    }
    if matches!(
        pid_lower.as_str(),
        "google" | "google-ai-plan" | "google-vertex" | "gemini"
    ) || pid_lower.starts_with("google-")
    {
        return ("antigravity".to_string(), "Antigravity".to_string());
    }
    if matches!(pid_lower.as_str(), "anthropic" | "claude") {
        return ("anthropic".to_string(), "Anthropic".to_string());
    }
    if matches!(pid_lower.as_str(), "openai" | "chatgpt") {
        return ("openai".to_string(), "OpenAI".to_string());
    }
    if pid_lower == "deepseek" {
        return ("deepseek".to_string(), "DeepSeek".to_string());
    }
    if pid_lower == "openrouter" {
        return ("openrouter".to_string(), "OpenRouter".to_string());
    }

    // Priority 3: config display name fallback & unknown custom provider
    if let Some(name) = cfg.and_then(|c| c.name.as_deref()) {
        let nl = name.to_lowercase();
        if nl.contains("bailian") || nl.contains("dashscope") || nl.contains("aliyun") {
            return ("bailian".to_string(), "阿里云百炼".to_string());
        }
        if nl.contains("volc") || nl.contains("volcano") || nl.contains("ark") {
            return ("ark".to_string(), "火山方舟".to_string());
        }
        if nl.contains("local") || nl.contains("ollama") || nl.contains("omlx") {
            return ("local".to_string(), "本地模型".to_string());
        }
        return (
            format!("oc_{}", sanitize_provider_slug(&pid_lower)),
            name.trim().to_string(),
        );
    }

    (
        format!("oc_{}", sanitize_provider_slug(&pid_lower)),
        raw_pid.to_string(),
    )
}

fn scan_opencode(
    buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    min_date: &str,
    cutoff_ts_ms: i64,
) {
    let db_path = opencode_db_path();
    let cfg_map = load_opencode_provider_configs();
    scan_opencode_db(&db_path, &cfg_map, buckets, min_date, cutoff_ts_ms);
}

fn scan_opencode_db(
    db_path: &Path,
    cfg_map: &HashMap<String, OpenCodeProviderConfig>,
    buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    min_date: &str,
    cutoff_ts_ms: i64,
) {
    if !db_path.exists() {
        return;
    }
    let Ok(conn) = Connection::open_with_flags(
        db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) else {
        return;
    };
    let _ = conn.busy_timeout(Duration::from_millis(1500));

    let Ok(mut stmt) = conn.prepare(
        "SELECT session_id, \
                COALESCE(CAST(json_extract(data, '$.time.created') AS INTEGER), time_created) AS ts_ms, \
                data \
         FROM session_message \
         WHERE COALESCE(CAST(json_extract(data, '$.time.created') AS INTEGER), time_created) >= ?1 \
           AND json_extract(data, '$.tokens') IS NOT NULL",
    ) else {
        return;
    };

    let Ok(rows) = stmt.query_map(params![cutoff_ts_ms], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, i64>(1)?,
            row.get::<_, String>(2)?,
        ))
    }) else {
        return;
    };

    for row_res in rows {
        let Ok((sid, tc_ms, data_str)) = row_res else {
            continue;
        };
        let Ok(obj) = serde_json::from_str::<Value>(&data_str) else {
            continue;
        };
        let Some(tok) = obj.get("tokens").and_then(|v| v.as_object()) else {
            continue;
        };
        let Some(dt_utc) = chrono::Utc.timestamp_millis_opt(tc_ms).single() else {
            continue;
        };
        let dk = dt_utc.with_timezone(&Local).format("%Y-%m-%d").to_string();
        if dk.as_str() < min_date {
            continue;
        }

        let inp = tok.get("input").and_then(|v| v.as_u64()).unwrap_or(0);
        let cache_read = tok
            .get("cache")
            .and_then(|c| c.get("read"))
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        let cache_write = tok
            .get("cache")
            .and_then(|c| c.get("write"))
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        let cache = cache_read + cache_write;
        let out_t = tok.get("output").and_then(|v| v.as_u64()).unwrap_or(0)
            + tok.get("reasoning").and_then(|v| v.as_u64()).unwrap_or(0);
        if inp + cache + out_t == 0 {
            continue;
        }

        let provider_id = obj
            .pointer("/model/providerID")
            .and_then(|v| v.as_str())
            .filter(|s| !s.trim().is_empty())
            .or_else(|| {
                obj.get("providerID")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.trim().is_empty())
            });

        let model_raw = obj
            .pointer("/model/id")
            .and_then(|v| v.as_str())
            .or_else(|| obj.get("modelID").and_then(|v| v.as_str()))
            .or_else(|| obj.get("model").and_then(|v| v.as_str()))
            .unwrap_or("opencode");
        let model = pretty_model_name(model_raw);

        let (bucket_id, bucket_name) = classify_opencode_provider(provider_id, cfg_map);
        let (_, day_map) = buckets
            .entry(bucket_id)
            .or_insert_with(|| (bucket_name, HashMap::new()));
        let acc = day_map.entry(dk).or_default();
        acc.input += inp;
        acc.cache += cache;
        acc.output += out_t;
        acc.sessions.insert(sid);
        let m = acc.models.entry(model).or_default();
        m.input += inp;
        m.cache += cache;
        m.output += out_t;
    }
}

fn scan_codex(out: &mut HashMap<String, DayAgentAccum>, min_date: &str, cutoff_sys: SystemTime) {
    let root = PathBuf::from(home_dir()).join(".codex/sessions");
    let mut files = Vec::new();
    collect_jsonl_recursive(&root, 4, cutoff_sys, &mut files);

    for path in files {
        let sid = path
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_default();
        let Ok(file) = File::open(&path) else {
            continue;
        };
        let reader = BufReader::with_capacity(64 * 1024, file);
        let mut current_model = "Codex".to_string();
        let mut prev_total_sig: Option<(u64, u64, u64)> = None;

        for line_res in reader.lines() {
            let Ok(line) = line_res else {
                continue;
            };
            let is_tc = line.contains("\"turn_context\"");
            let is_tok = line.contains("\"token_count\"");
            if !is_tc && !is_tok {
                continue;
            }
            let Ok(obj) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            let ty = obj.get("type").and_then(|v| v.as_str()).unwrap_or("");
            if ty == "turn_context" {
                if let Some(m) = obj.pointer("/payload/model").and_then(|v| v.as_str()) {
                    current_model = pretty_model_name(m);
                }
                continue;
            }
            if ty != "event_msg" {
                continue;
            }
            let Some(pl) = obj.get("payload").and_then(|v| v.as_object()) else {
                continue;
            };
            if pl.get("type").and_then(|v| v.as_str()) != Some("token_count") {
                continue;
            }
            let Some(info) = pl.get("info").and_then(|v| v.as_object()) else {
                continue;
            };
            let Some(tot_u) = info.get("total_token_usage").and_then(|v| v.as_object()) else {
                continue;
            };
            let sig = (
                tot_u.get("input_tokens").and_then(|v| v.as_u64()).unwrap_or(0),
                tot_u.get("output_tokens").and_then(|v| v.as_u64()).unwrap_or(0),
                tot_u.get("total_tokens").and_then(|v| v.as_u64()).unwrap_or(0),
            );
            if prev_total_sig == Some(sig) {
                continue;
            }
            prev_total_sig = Some(sig);

            let Some(last_u) = info.get("last_token_usage").and_then(|v| v.as_object()) else {
                continue;
            };
            let Some(ts) = obj.get("timestamp").and_then(|v| v.as_str()) else {
                continue;
            };
            let Ok(dt) = DateTime::parse_from_rfc3339(ts) else {
                continue;
            };
            let dk = dt.with_timezone(&Local).format("%Y-%m-%d").to_string();
            if dk.as_str() < min_date {
                continue;
            }

            // In OpenAI Codex, `input_tokens` INCLUDES `cached_input_tokens`.
            let raw_inp = last_u
                .get("input_tokens")
                .and_then(|v| v.as_u64())
                .unwrap_or(0);
            let cached = last_u
                .get("cached_input_tokens")
                .and_then(|v| v.as_u64())
                .unwrap_or(0);
            let uncached_inp = raw_inp.saturating_sub(cached);
            let out_t = last_u
                .get("output_tokens")
                .and_then(|v| v.as_u64())
                .unwrap_or(0);
            if uncached_inp + cached + out_t == 0 {
                continue;
            }

            let acc = out.entry(dk).or_default();
            acc.input += uncached_inp;
            acc.cache += cached;
            acc.output += out_t;
            acc.sessions.insert(sid.clone());
            let m = acc.models.entry(current_model.clone()).or_default();
            m.input += uncached_inp;
            m.cache += cached;
            m.output += out_t;
        }
    }
}

fn collect_jsonl_recursive(dir: &Path, max_depth: usize, cutoff_sys: SystemTime, out: &mut Vec<PathBuf>) {
    if max_depth == 0 {
        return;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let p = entry.path();
        if p.is_dir() {
            collect_jsonl_recursive(&p, max_depth - 1, cutoff_sys, out);
        } else if p.extension().and_then(|e| e.to_str()) == Some("jsonl") {
            if let Ok(meta) = fs::metadata(&p) {
                if let Ok(mtime) = meta.modified() {
                    if mtime >= cutoff_sys {
                        out.push(p);
                    }
                }
            }
        }
    }
}

fn pretty_model_name(raw: &str) -> String {
    let s = raw.trim();
    if s.is_empty() {
        return "Default".to_string();
    }
    match s {
        "gemini-4-carbon-high" => "Gemini Carbon High".to_string(),
        "gemini-4-carbon-medium" => "Gemini Carbon Med".to_string(),
        "gemini-4-carbon-low" => "Gemini Carbon Low".to_string(),
        "gemini-4-neon-high" => "Gemini Neon High".to_string(),
        "gemini-4-neon-xhigh" => "Gemini Neon XHigh".to_string(),
        "gemini-4-neon-medium" => "Gemini Neon Med".to_string(),
        "gemini-4-hydrogen-high" => "Gemini Hydrogen".to_string(),
        "gemini-4-hydrogen-tiered-high" => "Gemini Hydrogen".to_string(),
        "gemini-helium-tiered-xhigh" => "Gemini Helium XHigh".to_string(),
        "gemini-pro-orchestrator" => "Orchestrator Carbon".to_string(),
        "gemini-pro-orchestrator-neon" => "Orchestrator Neon".to_string(),
        _ => {
            let trimmed = s.strip_suffix(":latest").unwrap_or(s);
            trimmed.replace("-tiered-", " ")
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cfg_with(url: Option<&str>, name: Option<&str>) -> OpenCodeProviderConfig {
        OpenCodeProviderConfig {
            base_url: url.map(str::to_string),
            name: name.map(str::to_string),
        }
    }

    #[test]
    fn strip_jsonc_preserves_urls_and_removes_comments() {
        let raw = r#"{
            // top comment
            "provider": {
                "p1": { /* block comment */ "options": { "baseURL": "https://ark.cn-beijing.volces.com/api/plan/v3" } }
            }
        }"#;
        let cleaned = strip_jsonc_comments(raw);
        let v: Value = serde_json::from_str(&cleaned).expect("valid json after strip");
        assert_eq!(
            v.pointer("/provider/p1/options/baseURL").and_then(|s| s.as_str()),
            Some("https://ark.cn-beijing.volces.com/api/plan/v3")
        );
    }

    #[test]
    fn classify_by_base_url_overrides_arbitrary_id() {
        let mut cfg = HashMap::new();
        cfg.insert(
            "custom_qwen".to_string(),
            cfg_with(
                Some("https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1"),
                Some("Custom Qwen"),
            ),
        );
        cfg.insert(
            "my_dash".to_string(),
            cfg_with(Some("https://dashscope.example.net/v1"), None),
        );
        cfg.insert(
            "custom_ark".to_string(),
            cfg_with(
                Some("https://ark.cn-beijing.volces.com/api/plan/v3"),
                Some("Volc"),
            ),
        );
        cfg.insert(
            "custom_volc".to_string(),
            cfg_with(Some("https://proxy.volcengine.com/v1"), None),
        );
        cfg.insert(
            "local_ip".to_string(),
            cfg_with(Some("http://127.0.0.1:8000/v1"), Some("oMLX")),
        );
        cfg.insert(
            "local_name".to_string(),
            cfg_with(Some("http://localhost:11434/v1"), Some("Ollama")),
        );
        cfg.insert(
            "local_v6".to_string(),
            cfg_with(Some("http://[::1]:1234/v1"), None),
        );
        cfg.insert(
            "local_mdns".to_string(),
            cfg_with(Some("http://mac-studio.local:8080/v1"), None),
        );

        assert_eq!(
            classify_opencode_provider(Some("custom_qwen"), &cfg),
            ("bailian".to_string(), "阿里云百炼".to_string())
        );
        assert_eq!(
            classify_opencode_provider(Some("my_dash"), &cfg),
            ("bailian".to_string(), "阿里云百炼".to_string())
        );
        assert_eq!(
            classify_opencode_provider(Some("custom_ark"), &cfg),
            ("ark".to_string(), "火山方舟".to_string())
        );
        assert_eq!(
            classify_opencode_provider(Some("custom_volc"), &cfg),
            ("ark".to_string(), "火山方舟".to_string())
        );
        assert_eq!(
            classify_opencode_provider(Some("local_ip"), &cfg),
            ("local".to_string(), "本地模型".to_string())
        );
        assert_eq!(
            classify_opencode_provider(Some("local_name"), &cfg),
            ("local".to_string(), "本地模型".to_string())
        );
        assert_eq!(
            classify_opencode_provider(Some("local_v6"), &cfg),
            ("local".to_string(), "本地模型".to_string())
        );
        assert_eq!(
            classify_opencode_provider(Some("local_mdns"), &cfg),
            ("local".to_string(), "本地模型".to_string())
        );
    }

    #[test]
    fn classify_provider_id_fallbacks_and_unknown_custom() {
        let mut cfg = HashMap::new();
        cfg.insert(
            "my-corp".to_string(),
            cfg_with(Some("https://llm.mycorp.internal/v1"), Some("MyCorp AI")),
        );

        assert_eq!(
            classify_opencode_provider(Some("bailian-cli"), &cfg).0,
            "bailian"
        );
        assert_eq!(
            classify_opencode_provider(Some("agent-plan"), &cfg).0,
            "ark"
        );
        assert_eq!(
            classify_opencode_provider(Some("omlx"), &cfg).0,
            "local"
        );
        assert_eq!(
            classify_opencode_provider(Some("ollama"), &cfg).0,
            "local"
        );
        assert_eq!(
            classify_opencode_provider(Some("opencode-go"), &cfg).0,
            "opencode"
        );
        assert_eq!(
            classify_opencode_provider(Some("opencode"), &cfg).0,
            "opencode"
        );
        assert_eq!(
            classify_opencode_provider(Some("google-ai-plan"), &cfg),
            ("antigravity".to_string(), "Antigravity".to_string())
        );
        assert_eq!(
            classify_opencode_provider(Some("gemini"), &cfg),
            ("antigravity".to_string(), "Antigravity".to_string())
        );
        cfg.insert(
            "custom-gapi".to_string(),
            cfg_with(Some("https://generativelanguage.googleapis.com/v1beta"), None),
        );
        assert_eq!(
            classify_opencode_provider(Some("custom-gapi"), &cfg),
            ("antigravity".to_string(), "Antigravity".to_string())
        );
        assert_eq!(classify_opencode_provider(None, &cfg).0, "opencode");
        assert_eq!(
            classify_opencode_provider(Some("my-corp"), &cfg),
            ("oc_my_corp".to_string(), "MyCorp AI".to_string())
        );
    }

    #[test]
    fn scan_opencode_db_splits_providers_and_computes_tokens() {
        let tmp_dir = std::env::temp_dir().join(format!(
            "quotabar_stats_test_{}_{}",
            std::process::id(),
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        fs::create_dir_all(&tmp_dir).unwrap();
        let db_path = tmp_dir.join("opencode.db");

        let conn = Connection::open(&db_path).unwrap();
        conn.execute(
            "CREATE TABLE session_message (id TEXT, session_id TEXT, type TEXT, seq INT, time_created INT, time_updated INT, data TEXT)",
            [],
        )
        .unwrap();

        let now_ms = Local::now().timestamp_millis();
        let today_key = Local::now().format("%Y-%m-%d").to_string();
        let rows = [
            (
                "m1",
                "s1",
                now_ms - 10_000,
                serde_json::json!({
                    "providerID": null,
                    "time": { "created": now_ms - 10_000 },
                    "model": { "id": "qwen4-max", "providerID": "custom-qwen" },
                    "tokens": { "input": 100, "output": 20, "reasoning": 5, "cache": { "read": 50, "write": 10 } }
                }),
            ),
            (
                "m2",
                "s1",
                now_ms - 8_000,
                serde_json::json!({
                    "providerID": null,
                    "time": { "created": now_ms - 8_000 },
                    "model": { "id": "deepseek-v4.1-flash-1214", "providerID": "agent-plan" },
                    "tokens": { "input": 200, "output": 30, "reasoning": 10, "cache": { "read": 100, "write": 0 } }
                }),
            ),
            (
                "m3",
                "s2",
                now_ms - 6_000,
                serde_json::json!({
                    "providerID": null,
                    "time": { "created": now_ms - 6_000 },
                    "model": { "id": "Qwen4-35B-A3B-oQ4e-mtp", "providerID": "omlx" },
                    "tokens": { "input": 50, "output": 10, "reasoning": 0, "cache": { "read": 25, "write": 5 } }
                }),
            ),
            (
                "m4",
                "s3",
                now_ms - 4_000,
                serde_json::json!({
                    "providerID": null,
                    "time": { "created": now_ms - 4_000 },
                    "model": { "id": "c-qwen4-35b:latest", "providerID": "ollama" },
                    "tokens": { "input": 40, "output": 5, "reasoning": 0, "cache": { "read": 10, "write": 0 } }
                }),
            ),
            (
                "m5",
                "s4",
                now_ms - 2_000,
                serde_json::json!({
                    "providerID": null,
                    "time": { "created": now_ms - 2_000 },
                    "model": { "id": "kimi-k3.1-pro", "providerID": "opencode-go" },
                    "tokens": { "input": 30, "output": 4, "reasoning": 2, "cache": { "read": 15, "write": 0 } }
                }),
            ),
            (
                "m6",
                "s5",
                now_ms - 1_000,
                serde_json::json!({
                    "providerID": null,
                    "time": { "created": now_ms - 1_000 },
                    "model": { "id": "gemini-4-hydrogen", "providerID": "google-ai-plan" },
                    "tokens": { "input": 60, "output": 8, "reasoning": 2, "cache": { "read": 30, "write": 0 } }
                }),
            ),
        ];

        for (id, sid, tc, data) in rows {
            conn.execute(
                "INSERT INTO session_message VALUES (?1, ?2, 'assistant', 1, ?3, ?3, ?4)",
                params![id, sid, tc, data.to_string()],
            )
            .unwrap();
        }
        drop(conn);

        let mut cfg = HashMap::new();
        cfg.insert(
            "custom-qwen".to_string(),
            cfg_with(
                Some("https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1"),
                Some("Bailian"),
            ),
        );
        cfg.insert(
            "agent-plan".to_string(),
            cfg_with(
                Some("https://ark.cn-beijing.volces.com/api/plan/v3"),
                Some("Volcano Engine"),
            ),
        );
        cfg.insert(
            "omlx".to_string(),
            cfg_with(Some("http://127.0.0.1:8000/v1"), Some("oMLX")),
        );

        let mut buckets = HashMap::new();
        let mut seeded_agy = DayAgentAccum::default();
        seeded_agy.input = 10;
        seeded_agy.cache = 20;
        seeded_agy.output = 5;
        seeded_agy.sessions.insert("agy-s0".to_string());
        seeded_agy.models.insert(
            "Gemini Carbon High".to_string(),
            ModelAccum {
                input: 10,
                cache: 20,
                output: 5,
            },
        );
        let mut agy_days = HashMap::new();
        agy_days.insert(today_key.clone(), seeded_agy);
        buckets.insert(
            "antigravity".to_string(),
            ("Antigravity".to_string(), agy_days),
        );

        scan_opencode_db(&db_path, &cfg, &mut buckets, &today_key, now_ms - 86_400_000);

        assert!(!buckets.contains_key("google"));
        let agy = &buckets["antigravity"].1[&today_key];
        assert_eq!(agy.input, 70); // 10 seeded + 60 google-ai-plan
        assert_eq!(agy.cache, 50); // 20 seeded + 30 google-ai-plan
        assert_eq!(agy.output, 15); // 5 seeded + 8 + 2
        assert_eq!(agy.sessions.len(), 2); // agy-s0 + s5
        assert!(agy.models.contains_key("gemini-4-hydrogen"));
        assert!(agy.models.contains_key("Gemini Carbon High"));

        let bailian = &buckets["bailian"].1[&today_key];
        assert_eq!(bailian.input, 100);
        assert_eq!(bailian.cache, 60); // 50 + 10
        assert_eq!(bailian.output, 25); // 20 + 5
        assert_eq!(bailian.sessions.len(), 1);
        assert!(bailian.models.contains_key("qwen4-max"));

        let ark = &buckets["ark"].1[&today_key];
        assert_eq!(ark.input, 200);
        assert_eq!(ark.cache, 100);
        assert_eq!(ark.output, 40); // 30 + 10
        assert_eq!(ark.sessions.len(), 1);

        let local = &buckets["local"].1[&today_key];
        assert_eq!(local.input, 90); // 50 + 40
        assert_eq!(local.cache, 40); // (25 + 5) + 10
        assert_eq!(local.output, 15); // 10 + 5
        assert_eq!(local.sessions.len(), 2); // s2 + s3

        let opc = &buckets["opencode"].1[&today_key];
        assert_eq!(opc.input, 30);
        assert_eq!(opc.cache, 15);
        assert_eq!(opc.output, 6); // 4 + 2
        assert_eq!(opc.sessions.len(), 1);

        let _ = fs::remove_dir_all(&tmp_dir);
    }
}
