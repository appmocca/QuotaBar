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

    // agent_id -> date_key -> DayAgentAccum
    let mut agy_days: HashMap<String, DayAgentAccum> = HashMap::new();
    let mut oc_days: HashMap<String, DayAgentAccum> = HashMap::new();
    let mut cx_days: HashMap<String, DayAgentAccum> = HashMap::new();

    scan_antigravity(&mut agy_days, &date_keys[0], cutoff_sys);
    scan_opencode(&mut oc_days, &date_keys[0], cutoff_ts_ms);
    scan_codex(&mut cx_days, &date_keys[0], cutoff_sys);

    let secs_today = (now.hour() * 3600 + now.minute() * 60 + now.second()) as f64;
    let day_frac = (secs_today / 86_400.0).clamp(0.05, 1.0);

    let agents_meta = [
        ("antigravity", "Antigravity", &agy_days),
        ("opencode", "OpenCode", &oc_days),
        ("codex", "Codex", &cx_days),
    ];

    let mut today_agents = Vec::new();
    let mut today_input = 0u64;
    let mut today_cache = 0u64;
    let mut today_output = 0u64;
    let mut today_sessions = 0usize;

    for (id, name, map) in agents_meta {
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
                let mut mrows: Vec<ModelUsageRow> = a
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

        for (id, name, map) in agents_meta {
            if let Some(a) = map.get(dk) {
                let t = a.total();
                d_in += a.input;
                d_cache += a.cache;
                d_out += a.output;
                d_sess += a.sessions.len();
                if t > 0 {
                    breakdowns.push(DailyAgentBreakdown {
                        id: id.to_string(),
                        name: name.to_string(),
                        total_tokens: t,
                    });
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

fn scan_opencode(out: &mut HashMap<String, DayAgentAccum>, min_date: &str, cutoff_ts_ms: i64) {
    let db_path = PathBuf::from(home_dir()).join(".local/share/opencode/opencode.db");
    if !db_path.exists() {
        return;
    }
    let Ok(conn) = Connection::open_with_flags(
        &db_path,
        OpenFlags::SQLITE_OPEN_READ_ONLY | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    ) else {
        return;
    };
    let _ = conn.busy_timeout(Duration::from_millis(1500));

    let Ok(mut stmt) = conn.prepare(
        "SELECT session_id, time_created, data FROM session_message WHERE time_created >= ?1",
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
        if !data_str.contains("\"tokens\"") {
            continue;
        }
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

        let model_raw = obj
            .get("model")
            .and_then(|m| {
                if let Some(id) = m.get("id").and_then(|v| v.as_str()) {
                    Some(id)
                } else {
                    m.as_str()
                }
            })
            .unwrap_or("opencode");
        let model = pretty_model_name(model_raw);

        let acc = out.entry(dk).or_default();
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
