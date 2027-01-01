use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct QuotaWindow {
    pub key: String,              // "5h" | "weekly" | "monthly"
    pub label: String,            // "5h" | "周" | "月"
    pub used_percent: f64,        // 0.0..=100.0
    pub pace_percent: Option<f64>,// 0.0..=100.0 elapsed fraction of current window
    pub reset_at: Option<String>, // RFC3339 UTC timestamp
    pub detail: Option<String>,   // e.g. "1,580 / 35,000 AFP"
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct QuotaEntry {
    pub id: String,               // "agy_gemini" | "agy_claude" | "codex" | "opencode" | "ark" | "bailian"
    pub short_tag: String,        // "AGY" | "CLD" | "CDX" | "OPC" | "ARK" | "BLN"
    pub name: String,
    pub plan: Option<String>,
    pub status: String,           // "ok" | "auth_required" | "error"
    pub message: Option<String>,
    pub windows: Vec<QuotaWindow>,
    pub primary_percent: Option<f64>,
    pub max_percent: Option<f64>,
    pub relogin_supported: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ModelUsageRow {
    pub model: String,
    pub total_tokens: u64,
    pub input_tokens: u64,
    pub cache_tokens: u64,
    pub output_tokens: u64,
    pub share_percent: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AgentUsageRow {
    pub id: String, // "antigravity" | "opencode" | "codex"
    pub name: String,
    pub total_tokens: u64,
    pub input_tokens: u64,
    pub cache_tokens: u64,
    pub output_tokens: u64,
    pub cache_hit_percent: f64,
    pub sessions: usize,
    pub pace_multiplier: Option<f64>,
    pub models: Vec<ModelUsageRow>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DailyAgentBreakdown {
    pub id: String,
    pub name: String,
    pub total_tokens: u64,
    #[serde(default)]
    pub input_tokens: Option<u64>,
    #[serde(default)]
    pub cache_tokens: Option<u64>,
    #[serde(default)]
    pub output_tokens: Option<u64>,
    #[serde(default)]
    pub cache_hit_percent: Option<f64>,
    #[serde(default)]
    pub sessions: Option<usize>,
    #[serde(default)]
    pub models: Vec<ModelUsageRow>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DailyUsageBar {
    pub date_key: String, // "2026-12-31"
    pub label: String,    // "12-31"
    pub total_tokens: u64,
    pub input_tokens: u64,
    pub cache_tokens: u64,
    pub output_tokens: u64,
    pub cache_hit_percent: f64,
    pub sessions: usize,
    pub agents: Vec<DailyAgentBreakdown>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LocalStats {
    pub today_total_tokens: u64,
    pub today_cache_hit_percent: f64,
    pub today_sessions: usize,
    pub today_agents: Vec<AgentUsageRow>,
    pub days: Vec<DailyUsageBar>,
    #[serde(default)]
    pub hours: Vec<DailyUsageBar>,
    #[serde(default)]
    pub months: Vec<DailyUsageBar>,
    #[serde(default)]
    pub as_of: Option<String>,
    #[serde(default)]
    pub first_seen_by_agent: std::collections::HashMap<String, String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Settings {
    /// "icon_only" | "auto" | "pin:<id>"
    #[serde(default = "default_display_mode")]
    pub display_mode: String,
}

fn default_display_mode() -> String {
    "auto".to_string()
}

impl Default for Settings {
    fn default() -> Self {
        Self {
            display_mode: default_display_mode(),
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AppPayload {
    pub updated_at: String, // RFC3339
    pub updated_hhmm: String,
    pub display_mode: String,
    pub autostart: bool,
    pub proxy_detected: Option<String>,
    pub refreshing: bool,
    pub quotas: Vec<QuotaEntry>,
    pub stats: LocalStats,
}

pub fn sanitize_text(raw: &str) -> String {
    let mut s = raw.replace(['\r', '\n', '\t'], " ");
    // Strip bearer tokens, API keys, JWTs, emails
    s = redact_pattern(&s, "Bearer ", "Bearer ***");
    s = redact_prefix(&s, "sk-", "sk-***");
    s = redact_prefix(&s, "ark-", "ark-***");
    s = redact_prefix(&s, "eyJ", "***");
    // Simple email redaction
    let mut cleaned_words = Vec::new();
    for word in s.split_whitespace() {
        if word.contains('@') && word.contains('.') && word.len() >= 5 {
            cleaned_words.push("***@***".to_string());
        } else {
            cleaned_words.push(word.to_string());
        }
    }
    let out = cleaned_words.join(" ");
    let trimmed: String = out.chars().take(120).collect();
    trimmed
}

fn redact_pattern(input: &str, marker: &str, replacement: &str) -> String {
    let mut result = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(idx) = rest.find(marker) {
        result.push_str(&rest[..idx]);
        result.push_str(replacement);
        let after = &rest[idx + marker.len()..];
        let skip = after
            .find(|c: char| c.is_whitespace() || c == '"' || c == '\'' || c == ',')
            .unwrap_or(after.len());
        rest = &after[skip..];
    }
    result.push_str(rest);
    result
}

fn redact_prefix(input: &str, prefix: &str, replacement: &str) -> String {
    let mut result = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(idx) = rest.find(prefix) {
        let after = &rest[idx + prefix.len()..];
        let tok_len = after
            .find(|c: char| {
                !(c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == '.' || c == '~')
            })
            .unwrap_or(after.len());
        if tok_len >= 10 {
            result.push_str(&rest[..idx]);
            result.push_str(replacement);
            rest = &after[tok_len..];
        } else {
            let step = idx + prefix.len();
            result.push_str(&rest[..step]);
            rest = &rest[step..];
        }
    }
    result.push_str(rest);
    result
}

pub fn clamp_pct(v: f64) -> f64 {
    if !v.is_finite() {
        return 0.0;
    }
    (v.clamp(0.0, 100.0) * 10.0).round() / 10.0
}
