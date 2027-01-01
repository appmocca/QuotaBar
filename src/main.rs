mod models;
mod proxy;
mod quotas;
mod settings;
mod stats;

use chrono::{Local, Utc};
use models::{AppPayload, LocalStats};
use proxy::build_clients;
use quotas::collect_all_quotas;
use settings::{is_autostart_enabled, load_settings, save_snapshot};
use stats::collect_local_stats;

async fn collect_full_payload() -> AppPayload {
    let settings = load_settings();
    let clients = build_clients().await;
    let proxy_detected = clients.proxy_url.clone();

    let (quotas, local_stats) = tokio::join!(
        collect_all_quotas(&clients),
        tokio::task::spawn_blocking(collect_local_stats),
    );

    let local_stats = local_stats.unwrap_or(LocalStats {
        today_total_tokens: 0,
        today_cache_hit_percent: 0.0,
        today_sessions: 0,
        today_agents: Vec::new(),
        days: Vec::new(),
        hours: Vec::new(),
        months: Vec::new(),
        as_of: None,
        first_seen_by_agent: std::collections::HashMap::new(),
    });

    let now_local = Local::now();
    let payload = AppPayload {
        updated_at: Utc::now().to_rfc3339(),
        updated_hhmm: now_local.format("%H:%M").to_string(),
        display_mode: settings.display_mode,
        autostart: is_autostart_enabled(),
        proxy_detected,
        refreshing: false,
        quotas,
        stats: local_stats,
    };
    save_snapshot(&payload);
    payload
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|a| a == "--stats-only") {
        let local_stats = collect_local_stats();
        println!(
            "{}",
            serde_json::to_string(&local_stats).expect("serialize stats")
        );
        return;
    }

    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .expect("tokio runtime");

    let payload = rt.block_on(collect_full_payload());
    let json = if args.iter().any(|a| a == "--dump-json") {
        serde_json::to_string_pretty(&payload).expect("serialize payload")
    } else {
        serde_json::to_string(&payload).expect("serialize payload")
    };
    println!("{json}");
}
