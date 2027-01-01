use crate::models::{
    AgentUsageRow, DailyAgentBreakdown, DailyUsageBar, LocalStats, ModelUsageRow,
};
use crate::proxy::home_dir;
use chrono::{DateTime, Datelike, Duration as ChronoDuration, Local, NaiveDate, NaiveTime, TimeZone, Timelike, Utc};
use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const STATS_CACHE_VERSION: i32 = 1;

fn default_stats_cache_path() -> PathBuf {
    PathBuf::from(home_dir()).join("Library/Application Support/QuotaBar/stats-cache.sqlite3")
}

fn file_mtime_ns(meta: &fs::Metadata) -> i64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos().min(i64::MAX as u128) as i64)
        .unwrap_or(0)
}

fn hour_key_for_dt<Tz: TimeZone>(dt: &DateTime<Tz>) -> String {
    let local_dt = dt.with_timezone(&Local);
    local_dt.format("%Y-%m-%dT%H:00:00%:z").to_string()
}

fn month_key_for_ym(year: i32, month: u32) -> String {
    format!("{:04}-{:02}", year, month)
}

fn build_time_windows(now: DateTime<Local>) -> (Vec<(String, String)>, Vec<(String, String)>, Vec<(String, String)>, i64, SystemTime, i64) {
    // 1. Rolling 24 local hourly slots (15-min UTC backward scan handles EVERY IANA timezone
    // including 30-min DST transitions like Australia/Lord_Howe and 45-min offsets).
    let now_utc = now.with_timezone(&Utc);
    let mut hour_slots_rev: Vec<(String, String)> = Vec::with_capacity(24);
    let mut seen_hours: HashSet<String> = HashSet::with_capacity(24);
    let mut oldest_sample_utc = now_utc;
    for step in 0i64..=120 {
        let sample_utc = now_utc - ChronoDuration::minutes(step * 15);
        let dt_local = sample_utc.with_timezone(&Local);
        let hk = dt_local.format("%Y-%m-%dT%H:00:00%:z").to_string();
        if seen_hours.insert(hk.clone()) {
            hour_slots_rev.push((hk, dt_local.format("%H").to_string()));
            oldest_sample_utc = sample_utc;
            if hour_slots_rev.len() == 24 {
                break;
            }
        }
    }
    hour_slots_rev.reverse();
    let hour_slots = hour_slots_rev;
    let cutoff_hour_ms = (oldest_sample_utc - ChronoDuration::hours(2)).timestamp_millis();

    // 2. Last 7 calendar days (including today)
    let today = now.date_naive();
    let start_day = today - ChronoDuration::days(6);
    let day_slots: Vec<(String, String)> = (0..=6)
        .map(|i| {
            let d = start_day + ChronoDuration::days(i);
            (d.format("%Y-%m-%d").to_string(), d.format("%m-%d").to_string())
        })
        .collect();

    // 3. Last 6 natural calendar months (including current month)
    let mut month_slots: Vec<(String, String)> = Vec::with_capacity(6);
    let cur_ym = now.year() * 12 + (now.month() as i32 - 1);
    for offset in (0..6).rev() {
        let total_m = cur_ym - offset;
        let y = total_m.div_euclid(12);
        let m = (total_m.rem_euclid(12) + 1) as u32;
        let mk = month_key_for_ym(y, m);
        month_slots.push((mk.clone(), mk));
    }

    let first_ym = cur_ym - 5;
    let fy = first_ym.div_euclid(12);
    let fm = (first_ym.rem_euclid(12) + 1) as u32;
    let first_month_day = NaiveDate::from_ymd_opt(fy, fm, 1).unwrap_or(start_day);
    let cutoff_naive = first_month_day.and_time(NaiveTime::from_hms_opt(0, 0, 0).unwrap());
    let cutoff_local = Local
        .from_local_datetime(&cutoff_naive)
        .earliest()
        .unwrap_or(now - ChronoDuration::days(185));
    let cutoff_6m_ms = cutoff_local.timestamp_millis();
    let cutoff_6m_sys = if cutoff_6m_ms > 0 {
        UNIX_EPOCH + Duration::from_millis((cutoff_6m_ms as u64).saturating_sub(86_400_000))
    } else {
        UNIX_EPOCH
    };

    (hour_slots, day_slots, month_slots, cutoff_6m_ms, cutoff_6m_sys, cutoff_hour_ms)
}

#[derive(Default)]
struct FileParseResult {
    session_id: String,
    first_date: Option<String>,
    // (granularity 'h'|'d'|'m', bucket_key, model) -> (input, cache, output)
    buckets: HashMap<(String, String, String), (u64, u64, u64)>,
}

fn current_tz_signature(now: DateTime<Local>) -> String {
    let tz_env = std::env::var("TZ").unwrap_or_default();
    let link = fs::read_link("/etc/localtime")
        .ok()
        .map(|p| p.to_string_lossy().to_string())
        .unwrap_or_default();
    format!("tz={}|link={}|off={}", tz_env, link, now.offset().local_minus_utc())
}

fn open_or_init_cache(cache_path: &Path, tz_sig: &str) -> Option<Connection> {
    if let Some(parent) = cache_path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let open_init = |path: &Path| -> rusqlite::Result<Connection> {
        let mut conn = Connection::open(path)?;
        conn.busy_timeout(Duration::from_millis(1500))?;
        let _ = conn.pragma_update(None, "journal_mode", "WAL");
        let _ = conn.pragma_update(None, "synchronous", "NORMAL");
        let ver: i32 = conn
            .query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if ver != STATS_CACHE_VERSION {
            let tx = conn.transaction()?;
            tx.execute_batch(
                "DROP TABLE IF EXISTS file_buckets;
                 DROP TABLE IF EXISTS file_index;
                 DROP TABLE IF EXISTS cache_meta;",
            )?;
            tx.commit()?;
        }
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS cache_meta (
                 key TEXT PRIMARY KEY,
                 value TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS file_index (
                 path TEXT PRIMARY KEY,
                 source TEXT NOT NULL,
                 mtime_ns INTEGER NOT NULL,
                 size INTEGER NOT NULL,
                 session_id TEXT NOT NULL,
                 first_date TEXT
             );
             CREATE TABLE IF NOT EXISTS file_buckets (
                 path TEXT NOT NULL,
                 granularity TEXT NOT NULL,
                 bucket_key TEXT NOT NULL,
                 agent_id TEXT NOT NULL,
                 model TEXT NOT NULL,
                 input_tokens INTEGER NOT NULL,
                 cache_tokens INTEGER NOT NULL,
                 output_tokens INTEGER NOT NULL,
                 PRIMARY KEY (path, granularity, bucket_key, agent_id, model)
             );
             CREATE INDEX IF NOT EXISTS idx_file_buckets_path ON file_buckets(path);
             PRAGMA user_version = 1;",
        )?;

        let stored_tz: Option<String> = conn
            .query_row(
                "SELECT value FROM cache_meta WHERE key = 'tz_sig'",
                [],
                |r| r.get(0),
            )
            .optional()?;
        if stored_tz.as_deref() != Some(tz_sig) {
            let tx = conn.transaction()?;
            tx.execute("DELETE FROM file_buckets", [])?;
            tx.execute("DELETE FROM file_index", [])?;
            tx.execute(
                "INSERT OR REPLACE INTO cache_meta (key, value) VALUES ('tz_sig', ?1)",
                params![tz_sig],
            )?;
            tx.commit()?;
        }
        Ok(conn)
    };

    match open_init(cache_path) {
        Ok(c) => Some(c),
        Err(rusqlite::Error::SqliteFailure(err, _))
            if matches!(
                err.code,
                rusqlite::ErrorCode::DatabaseCorrupt | rusqlite::ErrorCode::NotADatabase
            ) =>
        {
            let _ = fs::remove_file(cache_path);
            let _ = fs::remove_file(cache_path.with_extension("sqlite3-wal"));
            let _ = fs::remove_file(cache_path.with_extension("sqlite3-shm"));
            open_init(cache_path).ok()
        }
        Err(_) => None,
    }
}

fn load_cached_file(
    conn: &Connection,
    path_str: &str,
    expected_mtime_ns: i64,
    expected_size: i64,
) -> Option<FileParseResult> {
    let row: Option<(i64, i64, String, Option<String>)> = conn
        .query_row(
            "SELECT mtime_ns, size, session_id, first_date FROM file_index WHERE path = ?1",
            params![path_str],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .ok();
    let (m_ns, sz, sid, first_date) = row?;
    if m_ns != expected_mtime_ns || sz != expected_size {
        return None;
    }
    let mut stmt = conn
        .prepare_cached(
            "SELECT granularity, bucket_key, model, input_tokens, cache_tokens, output_tokens
             FROM file_buckets WHERE path = ?1",
        )
        .ok()?;
    let rows = stmt
        .query_map(params![path_str], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, i64>(4)?,
                r.get::<_, i64>(5)?,
            ))
        })
        .ok()?;
    let mut buckets = HashMap::new();
    for rr in rows {
        let Ok((g, bk, model, inp, cache, out_t)) = rr else {
            return None;
        };
        buckets.insert(
            (g, bk, model),
            (inp.max(0) as u64, cache.max(0) as u64, out_t.max(0) as u64),
        );
    }
    Some(FileParseResult {
        session_id: sid,
        first_date,
        buckets,
    })
}

fn save_cached_file(
    conn: &mut Connection,
    path_str: &str,
    source: &str,
    agent_id: &str,
    mtime_ns: i64,
    size: i64,
    parsed: &FileParseResult,
) {
    let Ok(tx) = conn.transaction() else {
        return;
    };
    let _ = tx.execute(
        "DELETE FROM file_buckets WHERE path = ?1",
        params![path_str],
    );
    let _ = tx.execute(
        "INSERT OR REPLACE INTO file_index (path, source, mtime_ns, size, session_id, first_date)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
        params![path_str, source, mtime_ns, size, parsed.session_id, parsed.first_date],
    );
    if let Ok(mut stmt) = tx.prepare_cached(
        "INSERT OR REPLACE INTO file_buckets
         (path, granularity, bucket_key, agent_id, model, input_tokens, cache_tokens, output_tokens)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
    ) {
        for ((g, bk, model), (inp, cache, out_t)) in &parsed.buckets {
            let _ = stmt.execute(params![
                path_str,
                g,
                bk,
                agent_id,
                model,
                *inp as i64,
                *cache as i64,
                *out_t as i64,
            ]);
        }
    }
    let _ = tx.commit();
}

fn prune_stale_cache(conn: &Connection, source: &str, live_paths: &HashSet<String>) {
    let Ok(mut stmt) = conn.prepare("SELECT path FROM file_index WHERE source = ?1") else {
        return;
    };
    let Ok(rows) = stmt.query_map(params![source], |r| r.get::<_, String>(0)) else {
        return;
    };
    let stale: Vec<String> = rows
        .flatten()
        .filter(|p| !live_paths.contains(p))
        .collect();
    for p in stale {
        let _ = conn.execute("DELETE FROM file_buckets WHERE path = ?1", params![p]);
        let _ = conn.execute("DELETE FROM file_index WHERE path = ?1", params![p]);
    }
}

fn update_first_seen(map: &mut HashMap<String, String>, agent_id: &str, date_str: &str) {
    if date_str.len() < 10 {
        return;
    }
    match map.get_mut(agent_id) {
        Some(existing) => {
            if date_str < existing.as_str() {
                *existing = date_str.to_string();
            }
        }
        None => {
            map.insert(agent_id.to_string(), date_str.to_string());
        }
    }
}

fn add_to_bucket(
    map: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    agent_id: &str,
    agent_name: &str,
    bucket_key: &str,
    sid: &str,
    model: &str,
    inp: u64,
    cache: u64,
    out_t: u64,
) {
    let (_, bmap) = map
        .entry(agent_id.to_string())
        .or_insert_with(|| (agent_name.to_string(), HashMap::new()));
    let acc = bmap.entry(bucket_key.to_string()).or_default();
    acc.input += inp;
    acc.cache += cache;
    acc.output += out_t;
    acc.sessions.insert(sid.to_string());
    let m = acc.models.entry(model.to_string()).or_default();
    m.input += inp;
    m.cache += cache;
    m.output += out_t;
}

fn merge_file_result(
    parsed: &FileParseResult,
    agent_id: &str,
    agent_name: &str,
    valid_hour_keys: &HashSet<&str>,
    min_day_key: &str,
    min_month_key: &str,
    hour_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    day_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    month_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    first_seen: &mut HashMap<String, String>,
) {
    if let Some(fd) = parsed.first_date.as_deref() {
        update_first_seen(first_seen, agent_id, fd);
    }
    for ((g, bk, model), (inp, cache, out_t)) in &parsed.buckets {
        match g.as_str() {
            "h" if valid_hour_keys.contains(bk.as_str()) => {
                add_to_bucket(
                    hour_buckets,
                    agent_id,
                    agent_name,
                    bk,
                    &parsed.session_id,
                    model,
                    *inp,
                    *cache,
                    *out_t,
                );
            }
            "d" if bk.as_str() >= min_day_key => {
                add_to_bucket(
                    day_buckets,
                    agent_id,
                    agent_name,
                    bk,
                    &parsed.session_id,
                    model,
                    *inp,
                    *cache,
                    *out_t,
                );
            }
            "m" if bk.as_str() >= min_month_key => {
                add_to_bucket(
                    month_buckets,
                    agent_id,
                    agent_name,
                    bk,
                    &parsed.session_id,
                    model,
                    *inp,
                    *cache,
                    *out_t,
                );
            }
            _ => {}
        }
    }
}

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

fn build_bars_from_slots(
    slots: &[(String, String)],
    active_agents: &[(String, String)],
    buckets: &HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
) -> Vec<DailyUsageBar> {
    let mut out = Vec::with_capacity(slots.len());
    for (key, label) in slots {
        let mut d_in = 0u64;
        let mut d_cache = 0u64;
        let mut d_out = 0u64;
        let mut d_sess = 0usize;
        let mut breakdowns = Vec::new();

        for (id, name) in active_agents {
            if let Some((_, map)) = buckets.get(id) {
                if let Some(a) = map.get(key) {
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
        out.push(DailyUsageBar {
            date_key: key.clone(),
            label: label.clone(),
            total_tokens: d_tot,
            input_tokens: d_in,
            cache_tokens: d_cache,
            output_tokens: d_out,
            cache_hit_percent: d_hit,
            sessions: d_sess,
            agents: breakdowns,
        });
    }
    out
}

pub fn collect_local_stats() -> LocalStats {
    let home = home_dir();
    let agy_bases = vec![
        PathBuf::from(&home).join(".gemini/antigravity/brain"),
        PathBuf::from(&home).join(".gemini/antigravity-cli/brain"),
    ];
    let oc_sources = discover_opencode_sources();
    let cx_home = codex_home_dir();
    let cache_path = default_stats_cache_path();
    collect_local_stats_from_sources(
        Local::now(),
        &agy_bases,
        &oc_sources,
        &cx_home,
        Some(&cache_path),
    )
}

fn collect_local_stats_from_sources(
    now: DateTime<Local>,
    agy_bases: &[PathBuf],
    oc_sources: &[(PathBuf, Option<PathBuf>)],
    codex_home: &Path,
    cache_path: Option<&Path>,
) -> LocalStats {
    let (hour_slots, day_slots, month_slots, cutoff_6m_ms, cutoff_6m_sys, cutoff_hour_ms) =
        build_time_windows(now);
    let valid_hour_keys: HashSet<&str> = hour_slots.iter().map(|(k, _)| k.as_str()).collect();
    let min_day_key = &day_slots[0].0;
    let min_month_key = &month_slots[0].0;
    let today_key = day_slots[6].0.clone();

    let tz_sig = current_tz_signature(now);
    let mut cache_conn = cache_path.and_then(|p| open_or_init_cache(p, &tz_sig));

    let baseline = [
        ("antigravity", "Antigravity"),
        ("opencode", "OpenCode"),
        ("codex", "Codex"),
    ];

    let mut hour_buckets: HashMap<String, (String, HashMap<String, DayAgentAccum>)> = HashMap::new();
    let mut day_buckets: HashMap<String, (String, HashMap<String, DayAgentAccum>)> = HashMap::new();
    let mut month_buckets: HashMap<String, (String, HashMap<String, DayAgentAccum>)> = HashMap::new();
    for (id, name) in baseline {
        hour_buckets.insert(id.to_string(), (name.to_string(), HashMap::new()));
        day_buckets.insert(id.to_string(), (name.to_string(), HashMap::new()));
        month_buckets.insert(id.to_string(), (name.to_string(), HashMap::new()));
    }
    let mut first_seen: HashMap<String, String> = HashMap::new();

    // 1. Antigravity JSONL (with incremental SQLite file cache)
    scan_antigravity_multi(
        agy_bases,
        &valid_hour_keys,
        min_day_key,
        min_month_key,
        cutoff_6m_sys,
        cache_conn.as_mut(),
        &mut hour_buckets,
        &mut day_buckets,
        &mut month_buckets,
        &mut first_seen,
    );

    // 2. OpenCode SQLite (single pass over 6-month indexed window)
    scan_opencode_multi(
        oc_sources,
        &valid_hour_keys,
        min_day_key,
        min_month_key,
        cutoff_6m_ms,
        cutoff_hour_ms,
        &mut hour_buckets,
        &mut day_buckets,
        &mut month_buckets,
        &mut first_seen,
    );

    // 3. Codex JSONL (active first, archived second, session-ID dedup + incremental cache)
    scan_codex_multi(
        codex_home,
        &valid_hour_keys,
        min_day_key,
        min_month_key,
        cutoff_6m_sys,
        cache_conn.as_mut(),
        &mut hour_buckets,
        &mut day_buckets,
        &mut month_buckets,
        &mut first_seen,
    );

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

    let mut all_seen_ids: HashMap<String, String> = HashMap::new();
    let mut period_totals: HashMap<String, u64> = HashMap::new();
    for (bmap, slots) in [
        (&hour_buckets, &hour_slots),
        (&day_buckets, &day_slots),
        (&month_buckets, &month_slots),
    ] {
        for (id, (name, inner)) in bmap {
            all_seen_ids.entry(id.clone()).or_insert_with(|| name.clone());
            let s: u64 = slots
                .iter()
                .filter_map(|(k, _)| inner.get(k))
                .map(|a| a.total())
                .sum();
            *period_totals.entry(id.clone()).or_insert(0) += s;
        }
    }

    let mut active_agents: Vec<(String, String)> = Vec::new();
    for id in canonical_order {
        if let Some(name) = all_seen_ids.get(id) {
            if baseline_set.contains(id) || period_totals.get(id).copied().unwrap_or(0) > 0 {
                active_agents.push((id.to_string(), name.clone()));
            }
        }
    }

    let mut custom_agents: Vec<(String, String, u64)> = all_seen_ids
        .iter()
        .filter(|(id, _)| !canonical_set.contains(id.as_str()))
        .filter_map(|(id, name)| {
            let total = period_totals.get(id).copied().unwrap_or(0);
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
        let map_opt = day_buckets.get(id).map(|(_, m)| m);
        let mut active_sum = 0u64;
        let mut active_days = 0u64;
        if let Some(map) = map_opt {
            for (dk, _) in &day_slots[..6] {
                if let Some(acc) = map.get(dk) {
                    let t = acc.total();
                    if t > 0 {
                        active_sum += t;
                        active_days += 1;
                    }
                }
            }
        }
        let avg_daily = if active_days > 0 {
            active_sum as f64 / active_days as f64
        } else {
            0.0
        };

        let acc = map_opt.and_then(|map| map.get(&today_key));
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

    let hours = build_bars_from_slots(&hour_slots, &active_agents, &hour_buckets);
    let days = build_bars_from_slots(&day_slots, &active_agents, &day_buckets);
    let months = build_bars_from_slots(&month_slots, &active_agents, &month_buckets);

    LocalStats {
        today_total_tokens,
        today_cache_hit_percent,
        today_sessions,
        today_agents,
        days,
        hours,
        months,
        as_of: Some(now.to_rfc3339()),
        first_seen_by_agent: first_seen,
    }
}

fn parse_antigravity_file(
    tf: &Path,
    sid: &str,
    min_month_key: &str,
    hour_cutoff_sys: SystemTime,
    mtime: SystemTime,
) -> FileParseResult {
    let mut res = FileParseResult {
        session_id: sid.to_string(),
        first_date: None,
        buckets: HashMap::new(),
    };
    let cache_hours = mtime >= hour_cutoff_sys;
    let Ok(file) = File::open(tf) else {
        return res;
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

        let local_dt = dt.with_timezone(&Local);
        let dk = local_dt.format("%Y-%m-%d").to_string();
        let mk = local_dt.format("%Y-%m").to_string();
        match &mut res.first_date {
            Some(fd) if dk.as_str() < fd.as_str() => *fd = dk.clone(),
            None => res.first_date = Some(dk.clone()),
            _ => {}
        }
        if mk.as_str() < min_month_key {
            continue;
        }
        let model = obj
            .get("model")
            .and_then(|v| v.as_str())
            .map(pretty_model_name)
            .unwrap_or_else(|| "Gemini".to_string());

        let m_entry = res
            .buckets
            .entry(("m".to_string(), mk, model.clone()))
            .or_insert((0, 0, 0));
        m_entry.0 += inp;
        m_entry.1 += cache;
        m_entry.2 += out_t;

        let d_entry = res
            .buckets
            .entry(("d".to_string(), dk, model.clone()))
            .or_insert((0, 0, 0));
        d_entry.0 += inp;
        d_entry.1 += cache;
        d_entry.2 += out_t;

        if cache_hours {
            let hk = hour_key_for_dt(&local_dt);
            let h_entry = res
                .buckets
                .entry(("h".to_string(), hk, model))
                .or_insert((0, 0, 0));
            h_entry.0 += inp;
            h_entry.1 += cache;
            h_entry.2 += out_t;
        }
    }
    res
}

#[allow(clippy::too_many_arguments)]
fn scan_antigravity_multi(
    bases: &[PathBuf],
    valid_hour_keys: &HashSet<&str>,
    min_day_key: &str,
    min_month_key: &str,
    cutoff_sys: SystemTime,
    mut cache_conn: Option<&mut Connection>,
    hour_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    day_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    month_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    first_seen: &mut HashMap<String, String>,
) {
    let hour_cutoff_sys = SystemTime::now()
        .checked_sub(Duration::from_secs(72 * 3600))
        .unwrap_or(UNIX_EPOCH);
    let mut live_paths: HashSet<String> = HashSet::new();

    for base in bases {
        let Ok(entries) = fs::read_dir(base) else {
            continue;
        };
        for entry in entries.flatten() {
            let sid = entry.file_name().to_string_lossy().to_string();
            let tf = entry.path().join(".system_generated/logs/transcript.jsonl");
            let Ok(meta) = fs::metadata(&tf) else {
                continue;
            };
            let mtime = meta.modified().unwrap_or(UNIX_EPOCH);
            if mtime < cutoff_sys {
                continue;
            }
            let path_str = tf.to_string_lossy().to_string();
            live_paths.insert(path_str.clone());
            let m_ns = file_mtime_ns(&meta);
            let sz = meta.len() as i64;

            let parsed = if let Some(conn) = cache_conn.as_deref() {
                if let Some(hit) = load_cached_file(conn, &path_str, m_ns, sz) {
                    hit
                } else {
                    let fresh = parse_antigravity_file(&tf, &sid, min_month_key, hour_cutoff_sys, mtime);
                    if let Some(conn_mut) = cache_conn.as_deref_mut() {
                        save_cached_file(conn_mut, &path_str, "antigravity", "antigravity", m_ns, sz, &fresh);
                    }
                    fresh
                }
            } else {
                parse_antigravity_file(&tf, &sid, min_month_key, hour_cutoff_sys, mtime)
            };

            merge_file_result(
                &parsed,
                "antigravity",
                "Antigravity",
                valid_hour_keys,
                min_day_key,
                min_month_key,
                hour_buckets,
                day_buckets,
                month_buckets,
                first_seen,
            );
        }
    }

    if let Some(conn) = cache_conn.as_deref() {
        prune_stale_cache(conn, "antigravity", &live_paths);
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

fn orca_opencode_accounts_dir() -> PathBuf {
    PathBuf::from(home_dir()).join("Library/Application Support/orca/managed-data-accounts/opencode")
}

fn discover_opencode_sources_in(
    default_db: PathBuf,
    orca_accounts_root: Option<PathBuf>,
) -> Vec<(PathBuf, Option<PathBuf>)> {
    let mut sources: Vec<(PathBuf, Option<PathBuf>)> = Vec::new();
    let mut seen_canon: HashSet<PathBuf> = HashSet::new();

    let mut push_unique = |db: PathBuf, cfg_dir: Option<PathBuf>| {
        if !db.exists() {
            return;
        }
        let canon = fs::canonicalize(&db).unwrap_or_else(|_| db.clone());
        if seen_canon.insert(canon) {
            sources.push((db, cfg_dir));
        }
    };

    push_unique(default_db, None);

    if let Some(root) = orca_accounts_root {
        if let Ok(entries) = fs::read_dir(&root) {
            let mut acct_dirs: Vec<PathBuf> = entries
                .flatten()
                .map(|e| e.path())
                .filter(|p| p.is_dir())
                .collect();
            acct_dirs.sort();
            for acct_dir in acct_dirs {
                let db = acct_dir.join("data/opencode/opencode.db");
                let cfg_dir = acct_dir.join("config/opencode");
                push_unique(db, cfg_dir.is_dir().then_some(cfg_dir));
            }
        }
    }

    sources
}

fn discover_opencode_sources() -> Vec<(PathBuf, Option<PathBuf>)> {
    discover_opencode_sources_in(opencode_db_path(), Some(orca_opencode_accounts_dir()))
}

fn load_opencode_provider_configs_from_dir(dir: &Path) -> HashMap<String, OpenCodeProviderConfig> {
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

fn load_opencode_provider_configs() -> HashMap<String, OpenCodeProviderConfig> {
    load_opencode_provider_configs_from_dir(&opencode_config_base_dir())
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

#[allow(clippy::too_many_arguments)]
fn scan_opencode_multi(
    sources: &[(PathBuf, Option<PathBuf>)],
    valid_hour_keys: &HashSet<&str>,
    min_day_key: &str,
    min_month_key: &str,
    cutoff_6m_ms: i64,
    cutoff_hour_ms: i64,
    hour_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    day_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    month_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    first_seen: &mut HashMap<String, String>,
) {
    if sources.is_empty() {
        return;
    }
    let global_cfg = load_opencode_provider_configs();
    let mut seen_msg_ids: HashSet<String> = HashSet::new();
    for (db_path, acct_cfg_dir) in sources {
        let cfg_map = match acct_cfg_dir {
            Some(dir) => {
                let mut merged = global_cfg.clone();
                for (k, v) in load_opencode_provider_configs_from_dir(dir) {
                    merged.insert(k, v);
                }
                merged
            }
            None => global_cfg.clone(),
        };
        scan_opencode_db_multi(
            db_path,
            &cfg_map,
            valid_hour_keys,
            min_day_key,
            min_month_key,
            cutoff_6m_ms,
            cutoff_hour_ms,
            &mut seen_msg_ids,
            hour_buckets,
            day_buckets,
            month_buckets,
            first_seen,
        );
    }
}

#[allow(clippy::too_many_arguments)]
fn scan_opencode_db_multi(
    db_path: &Path,
    cfg_map: &HashMap<String, OpenCodeProviderConfig>,
    valid_hour_keys: &HashSet<&str>,
    min_day_key: &str,
    min_month_key: &str,
    cutoff_6m_ms: i64,
    cutoff_hour_ms: i64,
    seen_msg_ids: &mut HashSet<String>,
    mut hour_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    day_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    month_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    first_seen: &mut HashMap<String, String>,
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

    let sql_cutoff = cutoff_6m_ms.saturating_sub(86_400_000);
    let Ok(mut stmt) = conn.prepare(
        "SELECT id, session_id, \
                COALESCE(CAST(json_extract(data, '$.time.created') AS INTEGER), time_created) AS ts_ms, \
                data \
         FROM session_message \
         WHERE time_created >= ?1 \
           AND json_valid(data) \
           AND json_extract(data, '$.tokens') IS NOT NULL",
    ) else {
        return;
    };

    let Ok(rows) = stmt.query_map(params![sql_cutoff], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, String>(1)?,
            row.get::<_, i64>(2)?,
            row.get::<_, String>(3)?,
        ))
    }) else {
        return;
    };

    for row_res in rows {
        let Ok((msg_id, sid, tc_ms, data_str)) = row_res else {
            continue;
        };
        if tc_ms < cutoff_6m_ms {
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
        let local_dt = dt_utc.with_timezone(&Local);
        let dk = local_dt.format("%Y-%m-%d").to_string();
        let mk = local_dt.format("%Y-%m").to_string();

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

        if !msg_id.is_empty() && !seen_msg_ids.insert(msg_id) {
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
        update_first_seen(first_seen, &bucket_id, &dk);

        if mk.as_str() >= min_month_key {
            add_to_bucket(
                month_buckets,
                &bucket_id,
                &bucket_name,
                &mk,
                &sid,
                &model,
                inp,
                cache,
                out_t,
            );
        }
        if dk.as_str() >= min_day_key {
            add_to_bucket(
                day_buckets,
                &bucket_id,
                &bucket_name,
                &dk,
                &sid,
                &model,
                inp,
                cache,
                out_t,
            );
        }
        if tc_ms >= cutoff_hour_ms {
            let hk = hour_key_for_dt(&local_dt);
            if valid_hour_keys.contains(hk.as_str()) {
                add_to_bucket(
                    &mut hour_buckets,
                    &bucket_id,
                    &bucket_name,
                    &hk,
                    &sid,
                    &model,
                    inp,
                    cache,
                    out_t,
                );
            }
        }
    }
}

#[cfg(test)]
fn scan_opencode_db(
    db_path: &Path,
    cfg_map: &HashMap<String, OpenCodeProviderConfig>,
    buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    min_date: &str,
    cutoff_ts_ms: i64,
    seen_msg_ids: &mut HashSet<String>,
) {
    let mut unused_h = HashMap::new();
    let mut unused_m = HashMap::new();
    let mut unused_fs = HashMap::new();
    let empty_hours = HashSet::new();
    scan_opencode_db_multi(
        db_path,
        cfg_map,
        &empty_hours,
        min_date,
        "9999",
        cutoff_ts_ms,
        i64::MAX,
        seen_msg_ids,
        &mut unused_h,
        buckets,
        &mut unused_m,
        &mut unused_fs,
    );
}

fn codex_home_dir() -> PathBuf {
    if let Ok(ch) = std::env::var("CODEX_HOME") {
        let trimmed = ch.trim();
        if !trimmed.is_empty() {
            return PathBuf::from(trimmed);
        }
    }
    PathBuf::from(home_dir()).join(".codex")
}

fn parse_codex_file(
    path: &Path,
    min_month_key: &str,
    hour_cutoff_sys: SystemTime,
    mtime: SystemTime,
) -> FileParseResult {
    let filename_sid = path
        .file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_default();
    let mut res = FileParseResult {
        session_id: filename_sid,
        first_date: None,
        buckets: HashMap::new(),
    };
    let cache_hours = mtime >= hour_cutoff_sys;
    let Ok(file) = File::open(path) else {
        return res;
    };
    let reader = BufReader::with_capacity(64 * 1024, file);
    let mut session_checked = false;
    let mut current_model = "Codex".to_string();
    let mut prev_total_sig: Option<(u64, u64, u64)> = None;
    let mut prev_totals: Option<(u64, u64, u64)> = None;

    for line_res in reader.lines() {
        let Ok(line) = line_res else {
            continue;
        };
        let is_meta = !session_checked && line.contains("\"session_meta\"");
        let is_tc = line.contains("\"turn_context\"");
        let is_tok = line.contains("\"token_count\"");
        if !is_meta && !is_tc && !is_tok {
            continue;
        }
        let Ok(obj) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        let ty = obj.get("type").and_then(|v| v.as_str()).unwrap_or("");
        if ty == "session_meta" {
            if let Some(meta_id) = obj
                .pointer("/payload/id")
                .and_then(|v| v.as_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                res.session_id = meta_id.to_string();
            }
            session_checked = true;
            continue;
        }
        if ty == "turn_context" {
            if let Some(m) = obj.pointer("/payload/model").and_then(|v| v.as_str()) {
                current_model = pretty_model_name(m);
            }
            continue;
        }
        if ty != "event_msg" {
            continue;
        }
        session_checked = true;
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
        let tot_inp = tot_u.get("input_tokens").and_then(|v| v.as_u64()).unwrap_or(0);
        let tot_cached = tot_u
            .get("cached_input_tokens")
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        let tot_out = tot_u
            .get("output_tokens")
            .and_then(|v| v.as_u64())
            .unwrap_or(0);
        let tot_all = tot_u.get("total_tokens").and_then(|v| v.as_u64()).unwrap_or(0);
        let sig = (tot_inp, tot_out, tot_all);
        if prev_total_sig == Some(sig) {
            continue;
        }

        let Some(ts) = obj.get("timestamp").and_then(|v| v.as_str()) else {
            continue;
        };
        let Ok(dt) = DateTime::parse_from_rfc3339(ts) else {
            continue;
        };

        let (raw_inp, cached, out_t) = if let Some(last_u) =
            info.get("last_token_usage").and_then(|v| v.as_object())
        {
            (
                last_u
                    .get("input_tokens")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0),
                last_u
                    .get("cached_input_tokens")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0),
                last_u
                    .get("output_tokens")
                    .and_then(|v| v.as_u64())
                    .unwrap_or(0),
            )
        } else if let Some((pi, pc, po)) = prev_totals {
            if tot_inp < pi || tot_cached < pc || tot_out < po {
                (tot_inp, tot_cached, tot_out)
            } else {
                (tot_inp - pi, tot_cached - pc, tot_out - po)
            }
        } else {
            (tot_inp, tot_cached, tot_out)
        };

        let uncached_inp = raw_inp.saturating_sub(cached);
        if uncached_inp + cached + out_t == 0 {
            continue;
        }

        prev_total_sig = Some(sig);
        prev_totals = Some((tot_inp, tot_cached, tot_out));

        let local_dt = dt.with_timezone(&Local);
        let dk = local_dt.format("%Y-%m-%d").to_string();
        let mk = local_dt.format("%Y-%m").to_string();
        match &mut res.first_date {
            Some(fd) if dk.as_str() < fd.as_str() => *fd = dk.clone(),
            None => res.first_date = Some(dk.clone()),
            _ => {}
        }
        if mk.as_str() < min_month_key {
            continue;
        }

        let m_entry = res
            .buckets
            .entry(("m".to_string(), mk, current_model.clone()))
            .or_insert((0, 0, 0));
        m_entry.0 += uncached_inp;
        m_entry.1 += cached;
        m_entry.2 += out_t;

        let d_entry = res
            .buckets
            .entry(("d".to_string(), dk, current_model.clone()))
            .or_insert((0, 0, 0));
        d_entry.0 += uncached_inp;
        d_entry.1 += cached;
        d_entry.2 += out_t;

        if cache_hours {
            let hk = hour_key_for_dt(&local_dt);
            let h_entry = res
                .buckets
                .entry(("h".to_string(), hk, current_model.clone()))
                .or_insert((0, 0, 0));
            h_entry.0 += uncached_inp;
            h_entry.1 += cached;
            h_entry.2 += out_t;
        }
    }
    res
}

#[allow(clippy::too_many_arguments)]
fn scan_codex_multi(
    codex_home: &Path,
    valid_hour_keys: &HashSet<&str>,
    min_day_key: &str,
    min_month_key: &str,
    cutoff_sys: SystemTime,
    mut cache_conn: Option<&mut Connection>,
    hour_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    day_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    month_buckets: &mut HashMap<String, (String, HashMap<String, DayAgentAccum>)>,
    first_seen: &mut HashMap<String, String>,
) {
    let mut files = Vec::new();
    let mut visited_dirs: HashSet<PathBuf> = HashSet::new();
    collect_jsonl_recursive(
        &codex_home.join("sessions"),
        6,
        cutoff_sys,
        &mut visited_dirs,
        &mut files,
    );
    collect_jsonl_recursive(
        &codex_home.join("archived_sessions"),
        6,
        cutoff_sys,
        &mut visited_dirs,
        &mut files,
    );

    let hour_cutoff_sys = SystemTime::now()
        .checked_sub(Duration::from_secs(72 * 3600))
        .unwrap_or(UNIX_EPOCH);
    let mut live_paths: HashSet<String> = HashSet::new();
    let mut seen_sessions: HashSet<String> = HashSet::new();

    for path in files {
        let Ok(meta) = fs::metadata(&path) else {
            continue;
        };
        let mtime = meta.modified().unwrap_or(UNIX_EPOCH);
        let m_ns = file_mtime_ns(&meta);
        let sz = meta.len() as i64;
        let path_str = path.to_string_lossy().to_string();
        live_paths.insert(path_str.clone());

        let parsed = if let Some(conn) = cache_conn.as_deref() {
            if let Some(hit) = load_cached_file(conn, &path_str, m_ns, sz) {
                hit
            } else {
                let fresh = parse_codex_file(&path, min_month_key, hour_cutoff_sys, mtime);
                if let Some(conn_mut) = cache_conn.as_deref_mut() {
                    save_cached_file(conn_mut, &path_str, "codex", "codex", m_ns, sz, &fresh);
                }
                fresh
            }
        } else {
            parse_codex_file(&path, min_month_key, hour_cutoff_sys, mtime)
        };

        if !seen_sessions.insert(parsed.session_id.clone()) {
            continue;
        }

        merge_file_result(
            &parsed,
            "codex",
            "Codex",
            valid_hour_keys,
            min_day_key,
            min_month_key,
            hour_buckets,
            day_buckets,
            month_buckets,
            first_seen,
        );
    }

    if let Some(conn) = cache_conn.as_deref() {
        prune_stale_cache(conn, "codex", &live_paths);
    }
}

#[cfg(test)]
fn scan_codex_home(
    codex_home: &Path,
    out: &mut HashMap<String, DayAgentAccum>,
    min_date: &str,
    cutoff_sys: SystemTime,
) {
    let mut hour_b = HashMap::new();
    let mut day_b = HashMap::new();
    let mut month_b = HashMap::new();
    let mut fs_map = HashMap::new();
    let empty_hours = HashSet::new();
    scan_codex_multi(
        codex_home,
        &empty_hours,
        min_date,
        "0000-01",
        cutoff_sys,
        None,
        &mut hour_b,
        &mut day_b,
        &mut month_b,
        &mut fs_map,
    );
    if let Some((_, m)) = day_b.remove("codex") {
        *out = m;
    }
}

fn collect_jsonl_recursive(
    dir: &Path,
    max_depth: usize,
    cutoff_sys: SystemTime,
    visited_dirs: &mut HashSet<PathBuf>,
    out: &mut Vec<PathBuf>,
) {
    if max_depth == 0 || !dir.exists() {
        return;
    }
    let canon = fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf());
    if !visited_dirs.insert(canon) {
        return;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let mut paths: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
    paths.sort();
    for p in paths {
        if p.is_dir() {
            collect_jsonl_recursive(&p, max_depth - 1, cutoff_sys, visited_dirs, out);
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

        let mut seen_ids = HashSet::new();
        scan_opencode_db(
            &db_path,
            &cfg,
            &mut buckets,
            &today_key,
            now_ms - 86_400_000,
            &mut seen_ids,
        );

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

    #[test]
    fn opencode_multi_db_orca_discovery_override_fallback_and_dedup() {
        let tmp_dir = std::env::temp_dir().join(format!(
            "quotabar_multi_db_test_{}_{}",
            std::process::id(),
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        let default_db = tmp_dir.join("default/opencode.db");
        let acct1_dir = tmp_dir.join("orca/acct-1");
        let acct1_db = acct1_dir.join("data/opencode/opencode.db");
        let acct1_cfg = acct1_dir.join("config/opencode");
        let acct2_dir = tmp_dir.join("orca/acct-2");
        let acct2_db = acct2_dir.join("data/opencode/opencode.db");
        let acct3_db = tmp_dir.join("orca/acct-corrupt/data/opencode/opencode.db");

        fs::create_dir_all(default_db.parent().unwrap()).unwrap();
        fs::create_dir_all(acct1_db.parent().unwrap()).unwrap();
        fs::create_dir_all(&acct1_cfg).unwrap();
        fs::create_dir_all(acct2_db.parent().unwrap()).unwrap();
        fs::create_dir_all(acct3_db.parent().unwrap()).unwrap();

        let now_ms = Local::now().timestamp_millis();
        let today_key = Local::now().format("%Y-%m-%d").to_string();

        // Write corrupt DB file to verify error isolation.
        fs::write(&acct3_db, b"not a sqlite db").unwrap();

        // Write acct1 override config mapping "alias-p" -> ark.
        fs::write(
            acct1_cfg.join("opencode.jsonc"),
            r#"{ // override
                "provider": { "alias-p": { "options": { "baseURL": "https://ark.cn-beijing.volces.com/api/v3" } } }
            }"#,
        )
        .unwrap();

        let setup_db = |p: &Path, items: &[(&str, &str, i64, Value)]| {
            let conn = Connection::open(p).unwrap();
            conn.execute(
                "CREATE TABLE session_message (id TEXT, session_id TEXT, type TEXT, seq INT, time_created INT, time_updated INT, data TEXT)",
                [],
            )
            .unwrap();
            for (id, sid, tc, data) in items {
                conn.execute(
                    "INSERT INTO session_message VALUES (?1, ?2, 'assistant', 1, ?3, ?3, ?4)",
                    params![id, sid, tc, data.to_string()],
                )
                .unwrap();
            }
        };

        // Shared message ID "dup-1" appears in both default and acct1 (must count ONCE).
        setup_db(
            &default_db,
            &[(
                "dup-1",
                "s-def",
                now_ms - 5_000,
                serde_json::json!({
                    "time": { "created": now_ms - 5_000 },
                    "model": { "id": "deepseek-v4.1", "providerID": "alias-p" },
                    "tokens": { "input": 100, "output": 10, "reasoning": 0, "cache": { "read": 0, "write": 0 } }
                }),
            )],
        );
        // Malformed row should be skipped safely by json_valid(data).
        {
            let conn = Connection::open(&default_db).unwrap();
            conn.execute(
                "INSERT INTO session_message VALUES ('bad-json', 's-bad', 'assistant', 1, ?1, ?1, '{broken')",
                params![now_ms - 3_000],
            )
            .unwrap();
        }
        setup_db(
            &acct1_db,
            &[
                (
                    "dup-1",
                    "s-def",
                    now_ms - 5_000,
                    serde_json::json!({
                        "time": { "created": now_ms - 5_000 },
                        "model": { "id": "deepseek-v4.1", "providerID": "alias-p" },
                        "tokens": { "input": 100, "output": 10, "reasoning": 0, "cache": { "read": 0, "write": 0 } }
                    }),
                ),
                (
                    "acct1-only",
                    "s-a1",
                    now_ms - 4_000,
                    serde_json::json!({
                        "time": { "created": now_ms - 4_000 },
                        "model": { "id": "ark-model", "providerID": "alias-p" },
                        "tokens": { "input": 200, "output": 20, "reasoning": 0, "cache": { "read": 50, "write": 0 } }
                    }),
                ),
            ],
        );
        // acct2 has NO config dir -> must fall back to global config ("bailian-cli" -> bailian).
        setup_db(
            &acct2_db,
            &[(
                "acct2-bln",
                "s-a2",
                now_ms - 2_000,
                serde_json::json!({
                    "time": { "created": now_ms - 2_000 },
                    "model": { "id": "qwen4-max", "providerID": "bailian-cli" },
                    "tokens": { "input": 300, "output": 30, "reasoning": 0, "cache": { "read": 70, "write": 0 } }
                }),
            )],
        );

        let sources = discover_opencode_sources_in(default_db, Some(tmp_dir.join("orca")));
        assert_eq!(sources.len(), 4);

        let mut global_cfg = HashMap::new();
        global_cfg.insert(
            "alias-p".to_string(),
            cfg_with(Some("https://opencode.ai/v1"), Some("OpenCode")),
        );
        let mut buckets: HashMap<String, (String, HashMap<String, DayAgentAccum>)> = HashMap::new();
        let mut seen = HashSet::new();
        for (db, cfg_dir) in sources {
            let cfg = match cfg_dir {
                Some(d) => {
                    let mut m = global_cfg.clone();
                    for (k, v) in load_opencode_provider_configs_from_dir(&d) {
                        m.insert(k, v);
                    }
                    m
                }
                None => global_cfg.clone(),
            };
            scan_opencode_db(&db, &cfg, &mut buckets, &today_key, now_ms - 86_400_000, &mut seen);
        }

        // dup-1 counted once under opencode (default scanned first).
        assert_eq!(buckets["opencode"].1[&today_key].total(), 110);
        // acct1-only uses acct1 jsonc override -> ark.
        assert_eq!(buckets["ark"].1[&today_key].total(), 270);
        // acct2 falls back to global/providerID -> bailian.
        assert_eq!(buckets["bailian"].1[&today_key].total(), 400);

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn codex_collector_dedups_archived_handles_delta_reset_and_models() {
        let tmp_dir = std::env::temp_dir().join(format!(
            "quotabar_codex_test_{}_{}",
            std::process::id(),
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        let sess_dir = tmp_dir.join("sessions/2027/01/01");
        let arch_dir = tmp_dir.join("archived_sessions");
        fs::create_dir_all(&sess_dir).unwrap();
        fs::create_dir_all(&arch_dir).unwrap();

        let now = Local::now();
        let today_key = now.format("%Y-%m-%d").to_string();
        let ts1 = (now - ChronoDuration::seconds(20)).to_rfc3339();
        let ts2 = (now - ChronoDuration::seconds(15)).to_rfc3339();
        let ts3 = (now - ChronoDuration::seconds(10)).to_rfc3339();
        let ts4 = (now - ChronoDuration::seconds(5)).to_rfc3339();

        let rollout = [
            serde_json::json!({"timestamp": ts1, "type": "session_meta", "payload": {"id": "sess-xyz"}}),
            serde_json::json!({"timestamp": ts1, "type": "turn_context", "payload": {"model": "gpt-6.3-astra"}}),
            // Turn 1 with last_token_usage (input includes cached_input_tokens).
            serde_json::json!({
                "timestamp": ts1,
                "type": "event_msg",
                "payload": {
                    "type": "token_count",
                    "info": {
                        "total_token_usage": {"input_tokens": 100, "cached_input_tokens": 40, "output_tokens": 20, "reasoning_output_tokens": 5, "total_tokens": 120},
                        "last_token_usage": {"input_tokens": 100, "cached_input_tokens": 40, "output_tokens": 20, "reasoning_output_tokens": 5, "total_tokens": 120}
                    }
                }
            }),
            // Duplicate replay of same cumulative signature -> skipped.
            serde_json::json!({
                "timestamp": ts2,
                "type": "event_msg",
                "payload": {
                    "type": "token_count",
                    "info": {
                        "total_token_usage": {"input_tokens": 100, "cached_input_tokens": 40, "output_tokens": 20, "reasoning_output_tokens": 5, "total_tokens": 120},
                        "last_token_usage": {"input_tokens": 100, "cached_input_tokens": 40, "output_tokens": 20, "reasoning_output_tokens": 5, "total_tokens": 120}
                    }
                }
            }),
            // Model switch + missing last_token_usage -> cumulative delta (raw +50, cached +20, out +10).
            serde_json::json!({"timestamp": ts3, "type": "turn_context", "payload": {"model": "gpt-6.4-mini"}}),
            serde_json::json!({
                "timestamp": ts3,
                "type": "event_msg",
                "payload": {
                    "type": "token_count",
                    "info": {
                        "total_token_usage": {"input_tokens": 150, "cached_input_tokens": 60, "output_tokens": 30, "total_tokens": 180}
                    }
                }
            }),
            // Counter reset + missing last_token_usage -> fresh totals (raw 30, cached 10, out 5).
            serde_json::json!({
                "timestamp": ts4,
                "type": "event_msg",
                "payload": {
                    "type": "token_count",
                    "info": {
                        "total_token_usage": {"input_tokens": 30, "cached_input_tokens": 10, "output_tokens": 5, "total_tokens": 35}
                    }
                }
            }),
        ];
        let body = rollout
            .iter()
            .map(|v| v.to_string())
            .collect::<Vec<_>>()
            .join("\n");
        fs::write(sess_dir.join("active.jsonl"), &body).unwrap();
        // Same session ID duplicated in archived_sessions -> must NOT double count!
        fs::write(arch_dir.join("archived_copy.jsonl"), &body).unwrap();

        let mut days = HashMap::new();
        let cutoff_sys = SystemTime::now() - Duration::from_secs(86_400);
        scan_codex_home(&tmp_dir, &mut days, &today_key, cutoff_sys);

        let acc = &days[&today_key];
        assert_eq!(acc.sessions.len(), 1);
        // Turn 1: raw 100 (uncached 60, cached 40), out 20
        // Turn 2: raw 50 (uncached 30, cached 20), out 10
        // Turn 3 (reset): raw 30 (uncached 20, cached 10), out 5
        assert_eq!(acc.input, 110);
        assert_eq!(acc.cache, 70);
        assert_eq!(acc.output, 35);
        assert_eq!(acc.models["gpt-6.3-astra"].input, 60);
        assert_eq!(acc.models["gpt-6.4-mini"].input, 50);

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn multi_bucket_aggregation_and_monthly_session_dedup() {
        let tmp_dir = std::env::temp_dir().join(format!("quotabar-multi-bucket-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        let agy_base = tmp_dir.join("agy");
        let log_dir = agy_base.join("sess-cross-day/.system_generated/logs");
        fs::create_dir_all(&log_dir).unwrap();
        let tf = log_dir.join("transcript.jsonl");

        // Fixed anchor on 2027-01-15 14:30:00 local time
        let now = Local
            .with_ymd_and_hms(2027, 1, 15, 14, 30, 0)
            .earliest()
            .unwrap();
        let ts_d1 = Local
            .with_ymd_and_hms(2027, 1, 14, 15, 10, 0)
            .earliest()
            .unwrap()
            .to_rfc3339();
        let ts_d2 = Local
            .with_ymd_and_hms(2027, 1, 15, 14, 10, 0)
            .earliest()
            .unwrap()
            .to_rfc3339();
        let body = [
            serde_json::json!({"type": "PLANNER_RESPONSE", "created_at": ts_d1, "model": "gemini-4-neon-high", "input_tokens": 100, "cache_read_tokens": 400, "output_tokens": 50}),
            serde_json::json!({"type": "PLANNER_RESPONSE", "created_at": ts_d2, "model": "gemini-4-neon-high", "input_tokens": 200, "cache_read_tokens": 800, "output_tokens": 100}),
        ]
        .iter()
        .map(|v| v.to_string())
        .collect::<Vec<_>>()
        .join("\n");
        fs::write(&tf, body).unwrap();

        let stats = collect_local_stats_from_sources(now, &[agy_base], &[], &tmp_dir.join("codex"), None);
        assert_eq!(stats.hours.len(), 24);
        assert_eq!(stats.days.len(), 7);
        assert_eq!(stats.months.len(), 6);
        assert!(stats.as_of.is_some());
        assert_eq!(stats.first_seen_by_agent.get("antigravity").map(String::as_str), Some("2027-01-14"));

        let h_last = &stats.hours[23];
        assert_eq!(h_last.total_tokens, 1100);
        assert_eq!(stats.hours[0].total_tokens, 550);

        let m_last = &stats.months[5];
        assert_eq!(m_last.date_key, "2027-01");
        assert_eq!(m_last.total_tokens, 1650);
        // Same session across 2 days must deduplicate to 1 session in the monthly bucket!
        assert_eq!(m_last.sessions, 1);
        assert_eq!(m_last.agents[0].sessions, Some(1));

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn incremental_sqlite_cache_hit_append_and_delete() {
        let tmp_dir = std::env::temp_dir().join(format!("quotabar-cache-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        let agy_base = tmp_dir.join("agy");
        let log_dir = agy_base.join("sess-cache/.system_generated/logs");
        fs::create_dir_all(&log_dir).unwrap();
        let tf = log_dir.join("transcript.jsonl");
        let cache_db = tmp_dir.join("stats-cache.sqlite3");

        let now = Local::now();
        let ts1 = (now - ChronoDuration::minutes(5)).to_rfc3339();
        let line1 = serde_json::json!({
            "type": "PLANNER_RESPONSE", "created_at": ts1, "model": "gemini-4-neon-high",
            "input_tokens": 100, "cache_read_tokens": 300, "output_tokens": 50
        })
        .to_string();
        fs::write(&tf, format!("{}\n", line1)).unwrap();

        let cold = collect_local_stats_from_sources(now, &[agy_base.clone()], &[], &tmp_dir.join("cx"), Some(&cache_db));
        let warm = collect_local_stats_from_sources(now, &[agy_base.clone()], &[], &tmp_dir.join("cx"), Some(&cache_db));
        assert_eq!(cold.today_total_tokens, 450);
        assert_eq!(warm.today_total_tokens, 450);
        assert_eq!(warm.months[5].total_tokens, 450);

        // Append a second line (changes size) -> cache refreshes incrementally
        let ts2 = (now - ChronoDuration::minutes(1)).to_rfc3339();
        let line2 = serde_json::json!({
            "type": "PLANNER_RESPONSE", "created_at": ts2, "model": "gemini-4-neon-high",
            "input_tokens": 200, "cache_read_tokens": 0, "output_tokens": 50
        })
        .to_string();
        fs::write(&tf, format!("{}\n{}\n", line1, line2)).unwrap();
        let after_append = collect_local_stats_from_sources(now, &[agy_base.clone()], &[], &tmp_dir.join("cx"), Some(&cache_db));
        assert_eq!(after_append.today_total_tokens, 700);
        assert_eq!(after_append.months[5].total_tokens, 700);

        // Delete the file -> pruned cleanly from cache and totals
        fs::remove_file(&tf).unwrap();
        let after_delete = collect_local_stats_from_sources(now, &[agy_base], &[], &tmp_dir.join("cx"), Some(&cache_db));
        assert_eq!(after_delete.today_total_tokens, 0);
        assert_eq!(after_delete.months[5].total_tokens, 0);

        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn cache_invalidates_on_timezone_signature_change() {
        let tmp_dir = std::env::temp_dir().join(format!("quotabar-tz-cache-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).unwrap();
        let db_path = tmp_dir.join("stats-cache.sqlite3");

        let mut c1 = open_or_init_cache(&db_path, "tz=Asia/Shanghai|link=|off=28800").unwrap();
        let mut fake = FileParseResult {
            session_id: "s1".to_string(),
            first_date: Some("2027-01-01".to_string()),
            buckets: HashMap::new(),
        };
        fake.buckets.insert(("d".to_string(), "2027-01-01".to_string(), "m1".to_string()), (10, 20, 30));
        save_cached_file(&mut c1, "/tmp/fake.jsonl", "antigravity", "antigravity", 123, 456, &fake);
        assert!(load_cached_file(&c1, "/tmp/fake.jsonl", 123, 456).is_some());
        drop(c1);

        // Same tz signature -> cache hit preserved
        let c_same = open_or_init_cache(&db_path, "tz=Asia/Shanghai|link=|off=28800").unwrap();
        assert!(load_cached_file(&c_same, "/tmp/fake.jsonl", 123, 456).is_some());
        drop(c_same);

        // Different tz signature -> cache cleared cleanly
        let c_diff = open_or_init_cache(&db_path, "tz=UTC|link=|off=0").unwrap();
        assert!(load_cached_file(&c_diff, "/tmp/fake.jsonl", 123, 456).is_none());
        let stored: String = c_diff
            .query_row("SELECT value FROM cache_meta WHERE key = 'tz_sig'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(stored, "tz=UTC|link=|off=0");
        drop(c_diff);
        let _ = fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn dst_hour_slots_membership_handles_offset_change() {
        // Simulate fall-back transition: slot 0 has +02:00, repeated hour has +01:00.
        // Lexicographical `>=` fails because "+01:00" < "+02:00" for the same wall-clock hour.
        let k_early = "2026-10-25T02:00:00+02:00";
        let k_late = "2026-10-25T02:00:00+01:00";
        assert!(k_late < k_early); // proves why lexicographical >= was buggy

        let mut valid_keys: HashSet<&str> = HashSet::new();
        valid_keys.insert(k_early);
        valid_keys.insert(k_late);

        let mut parsed = FileParseResult {
            session_id: "dst-sess".to_string(),
            first_date: Some("2026-10-25".to_string()),
            buckets: HashMap::new(),
        };
        parsed.buckets.insert(("h".to_string(), k_late.to_string(), "m".to_string()), (100, 0, 10));

        let mut hb = HashMap::new();
        let mut db = HashMap::new();
        let mut mb = HashMap::new();
        let mut fs_map = HashMap::new();
        merge_file_result(&parsed, "antigravity", "Antigravity", &valid_keys, "2026-10-20", "2026-05", &mut hb, &mut db, &mut mb, &mut fs_map);
        assert_eq!(hb["antigravity"].1[k_late].total(), 110);
    }

    #[test]
    fn build_time_windows_covers_24_distinct_chronological_slots_for_events() {
        let anchors = [
            // Normal timestamp + actual Lord Howe 30-min DST spring-forward (2026-10-03 15:30Z)
            // & fall-back (2026-04-04 15:00Z) UTC instants
            Utc.with_ymd_and_hms(2026, 10, 3, 16, 15, 0).unwrap(),
            Utc.with_ymd_and_hms(2026, 4, 4, 16, 15, 0).unwrap(),
            Utc.with_ymd_and_hms(2027, 1, 1, 5, 30, 0).unwrap(),
        ];
        for anchor_utc in anchors {
            let now = anchor_utc.with_timezone(&Local);
            let (hour_slots, day_slots, month_slots, _, _, cutoff_hour_ms) = build_time_windows(now);
            assert_eq!(hour_slots.len(), 24);
            assert_eq!(day_slots.len(), 7);
            assert_eq!(month_slots.len(), 6);
            let valid: HashSet<&str> = hour_slots.iter().map(|(k, _)| k.as_str()).collect();
            assert_eq!(valid.len(), 24);
            // Every 15-minute event over the last 22 hours MUST land inside valid_hour_keys and pass cutoff_hour_ms.
            for step in 0i64..=(22 * 4) {
                let ev_utc = anchor_utc - ChronoDuration::minutes(step * 15);
                assert!(ev_utc.timestamp_millis() >= cutoff_hour_ms);
                let hk = hour_key_for_dt(&ev_utc);
                assert!(
                    valid.contains(hk.as_str()),
                    "missing hour slot {} for anchor {} step {}",
                    hk,
                    anchor_utc,
                    step
                );
            }
        }
    }

    #[test]
    fn cache_tz_invalidation_is_atomic_and_bypasses_when_locked() {
        let tmp_dir = std::env::temp_dir().join(format!("quotabar-tz-atomic-{}", std::process::id()));
        let _ = fs::remove_dir_all(&tmp_dir);
        fs::create_dir_all(&tmp_dir).unwrap();
        let db_path = tmp_dir.join("stats-cache.sqlite3");

        let mut c1 = open_or_init_cache(&db_path, "tz=Asia/Shanghai|link=|off=28800").unwrap();
        let mut fake = FileParseResult {
            session_id: "s1".to_string(),
            first_date: Some("2027-01-01".to_string()),
            buckets: HashMap::new(),
        };
        fake.buckets.insert(("d".to_string(), "2027-01-01".to_string(), "m1".to_string()), (10, 20, 30));
        save_cached_file(&mut c1, "/tmp/fake.jsonl", "antigravity", "antigravity", 123, 456, &fake);
        drop(c1);

        // Hold an EXCLUSIVE lock on another connection -> open_or_init_cache with a new tz_sig MUST return None cleanly.
        let locker = Connection::open(&db_path).unwrap();
        locker.execute_batch("BEGIN EXCLUSIVE;").unwrap();
        assert!(open_or_init_cache(&db_path, "tz=UTC|link=|off=0").is_none());
        locker.execute_batch("ROLLBACK;").unwrap();
        drop(locker);

        // Verify original tz_sig & row remained completely intact (zero partial update!).
        let verify = Connection::open(&db_path).unwrap();
        let sig: String = verify
            .query_row("SELECT value FROM cache_meta WHERE key = 'tz_sig'", [], |r| r.get(0))
            .unwrap();
        let idx_count: i64 = verify
            .query_row("SELECT COUNT(*) FROM file_index", [], |r| r.get(0))
            .unwrap();
        let bkt_count: i64 = verify
            .query_row("SELECT COUNT(*) FROM file_buckets", [], |r| r.get(0))
            .unwrap();
        assert_eq!(sig, "tz=Asia/Shanghai|link=|off=28800");
        assert_eq!(idx_count, 1);
        assert_eq!(bkt_count, 1);
        drop(verify);

        let _ = fs::remove_dir_all(&tmp_dir);
    }
}
