use crate::adapters::ml::embeddings::TEXT_MODEL_ID;
use crate::application::resources::{
    evaluate_heavy_ml_pause, is_pid_alive, read_daemon_state, unix_now, DaemonRuntimeState,
    ResourceGuardStatus,
};
use crate::config::AppConfig;
use crate::error::Result;
use crate::ipc;
use clap::Args;
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::fs;
use std::path::Path;
use std::time::Duration;

#[derive(Args, Debug)]
pub struct StatusArgs {
    /// Emit machine-readable JSON output
    #[arg(long)]
    pub json: bool,
}

fn read_live_pid(path: &Path) -> Option<i32> {
    let raw = fs::read_to_string(path).ok()?;
    let pid = raw.trim().parse::<i32>().ok()?;
    is_pid_alive(pid).then_some(pid)
}

pub fn collect_status(cfg: &AppConfig) -> Result<Value> {
    let now = unix_now();

    // Prefer the daemon's live channel; fall back to the heartbeat file when no
    // indexer is listening (the common case for `dsearch status` while idle).
    let live = ipc::query_status(&cfg.state_dir, Duration::from_millis(250));
    let live_state: Option<DaemonRuntimeState> = live
        .as_ref()
        .and_then(|value| value.get("state"))
        .and_then(|state| serde_json::from_value(state.clone()).ok());
    let live_guard: Option<ResourceGuardStatus> = live
        .as_ref()
        .and_then(|value| value.get("guard"))
        .and_then(|guard| serde_json::from_value(guard.clone()).ok());
    let source = if live.is_some() { "ipc" } else { "state-file" };

    let daemon_state = live_state.or_else(|| read_daemon_state(&cfg.daemon_state_path));
    let daemon_pid = read_live_pid(&cfg.daemon_pid_path).or_else(|| {
        daemon_state
            .as_ref()
            .map(|s| s.pid as i32)
            .filter(|pid| is_pid_alive(*pid))
    });
    let daemon_running = daemon_pid.is_some();
    let heartbeat_age = daemon_state
        .as_ref()
        .map(|s| now.saturating_sub(s.last_heartbeat));
    let daemon_healthy = daemon_running
        && heartbeat_age
            .map(|age| age <= cfg.settings.watch.reconcile_interval_seconds.max(60) * 2)
            .unwrap_or(true);
    let uptime_seconds = daemon_state
        .as_ref()
        .filter(|_| daemon_running)
        .map(|s| now.saturating_sub(s.started_at));

    let image_sync_running = read_live_pid(&cfg.img_lock_path).is_some();

    let mut ocr_queued: u64 = 0;
    let mut ocr_processing: u64 = 0;
    let mut ocr_failed: u64 = 0;
    let mut pdf_queued: u64 = 0;
    let mut pdf_processing: u64 = 0;
    let mut embedding_pending: u64 = 0;
    let mut indexed_files: u64 = 0;

    if cfg.db_path.is_file() {
        if let Ok(conn) = Connection::open(&cfg.db_path) {
            let _ = conn.busy_timeout(std::time::Duration::from_secs(2));
            indexed_files = conn
                .query_row("SELECT COUNT(*) FROM files", [], |row| row.get(0))
                .unwrap_or(0);
            if let Ok(mut stmt) =
                conn.prepare("SELECT task, status, COUNT(*) FROM model_jobs GROUP BY task, status")
            {
                if let Ok(rows) = stmt.query_map([], |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, u64>(2)?,
                    ))
                }) {
                    for row in rows.flatten() {
                        match (row.0.as_str(), row.1.as_str()) {
                            ("image_ocr", "queued") => ocr_queued = row.2,
                            ("image_ocr", "processing") => ocr_processing = row.2,
                            ("image_ocr", "failed") => ocr_failed = row.2,
                            ("pdf_pages", "queued") => pdf_queued = row.2,
                            ("pdf_pages", "processing") => pdf_processing = row.2,
                            _ => {}
                        }
                    }
                }
            }
            if cfg.embeddings_enabled {
                embedding_pending = conn
                    .query_row(
                        "SELECT COUNT(*) FROM files f
                         JOIN files_fts ON files_fts.path = f.path
                         WHERE f.is_dir = 0 AND LENGTH(TRIM(files_fts.body)) > 0
                           AND NOT EXISTS (
                               SELECT 1 FROM embedding_vectors ev
                               WHERE ev.path = f.path AND ev.model_id = ?1 AND ev.modality = 'text'
                           )",
                        params![TEXT_MODEL_ID],
                        |row| row.get(0),
                    )
                    .unwrap_or(0);
            }
        }
    }

    let guard = live_guard
        .unwrap_or_else(|| evaluate_heavy_ml_pause(&cfg.settings.resources, &cfg.state_dir));
    let active_workers = daemon_state
        .as_ref()
        .filter(|_| daemon_running)
        .map(|s| s.active_workers)
        .unwrap_or(0)
        + usize::from(image_sync_running);

    Ok(json!({
        "source": source,
        "daemon": {
            "running": daemon_running,
            "healthy": daemon_healthy,
            "pid": daemon_pid,
            "uptime_seconds": uptime_seconds,
            "last_heartbeat": daemon_state.as_ref().map(|s| s.last_heartbeat),
            "models_unloaded_total": daemon_state.as_ref().map(|s| s.models_unloaded_total).unwrap_or(0),
        },
        "queues": {
            "ocr_queued": ocr_queued,
            "ocr_processing": ocr_processing,
            "ocr_failed": ocr_failed,
            "pdf_queued": pdf_queued,
            "pdf_processing": pdf_processing,
            "embedding_pending": embedding_pending,
            "image_sync_running": image_sync_running,
            "active_workers": active_workers,
            "max_workers": cfg.settings.resources.max_workers,
            "indexed_files": indexed_files,
        },
        "pause": {
            "paused": guard.paused,
            "reason": guard.reason,
            "on_battery": guard.on_battery,
            "load_per_core": guard.load_per_core,
            "pause_on_battery": cfg.settings.resources.pause_on_battery,
            "max_cpu_load_per_core": cfg.settings.resources.max_cpu_load_per_core,
        },
        "resources": {
            "model_idle_timeout_seconds": cfg.settings.resources.model_idle_timeout_seconds,
            "max_workers": cfg.settings.resources.max_workers,
            "nice_level": cfg.settings.resources.nice_level,
            "ionice_idle": cfg.settings.resources.ionice_idle,
            "inference_threads": cfg.inference_threads,
            "embeddings_enabled": cfg.embeddings_enabled,
        }
    }))
}

pub fn run(args: StatusArgs, cfg: &AppConfig) -> Result<()> {
    let report = collect_status(cfg)?;
    if args.json {
        println!("{}", serde_json::to_string_pretty(&report)?);
    } else {
        let daemon_running = report["daemon"]["running"].as_bool().unwrap_or(false);
        let daemon_healthy = report["daemon"]["healthy"].as_bool().unwrap_or(false);
        let paused = report["pause"]["paused"].as_bool().unwrap_or(false);
        let pause_reason = report["pause"]["reason"].as_str().unwrap_or("none");
        println!(
            "daemon: {} (healthy={})",
            if daemon_running { "running" } else { "stopped" },
            daemon_healthy
        );
        println!(
            "queues: ocr={} active={} failed={} | pdf={} | embed_pending={} | workers={}/{}",
            report["queues"]["ocr_queued"],
            report["queues"]["ocr_processing"],
            report["queues"]["ocr_failed"],
            report["queues"]["pdf_queued"],
            report["queues"]["embedding_pending"],
            report["queues"]["active_workers"],
            report["queues"]["max_workers"],
        );
        println!(
            "pause:  {} (reason={}, battery={}, load/core={})",
            if paused { "paused" } else { "active" },
            pause_reason,
            report["pause"]["on_battery"],
            report["pause"]["load_per_core"]
                .as_f64()
                .map(|v| format!("{v:.2}"))
                .unwrap_or_else(|| "n/a".into()),
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::DsearchSettings;
    use std::path::PathBuf;

    #[test]
    fn status_report_contains_daemon_queues_and_pause_fields() {
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let state = std::env::temp_dir().join(format!("dsearch-status-{nonce}"));
        fs::create_dir_all(&state).unwrap();
        let mut settings = DsearchSettings::default();
        settings.resources.pause_on_battery = false;
        settings.resources.max_cpu_load_per_core = 0.0;
        let cfg = AppConfig {
            config_path: state.join("config.toml"),
            state_dir: state.clone(),
            db_path: state.join("missing.db"),
            cache_txt: state.join("files.txt"),
            rev_file: state.join("rev"),
            img_lock_path: state.join("image.pid"),
            daemon_pid_path: state.join("daemon.pid"),
            daemon_state_path: state.join("daemon-state.json"),
            models_dir: PathBuf::from("/tmp/models"),
            search_roots: Vec::new(),
            embeddings_enabled: false,
            inference_threads: 2,
            image_batch_size: 2,
            pdf_page_limit: 50,
            settings,
        };
        let status = collect_status(&cfg).unwrap();
        assert_eq!(status["daemon"]["running"], false);
        assert_eq!(status["queues"]["ocr_queued"], 0);
        assert_eq!(status["queues"]["embedding_pending"], 0);
        assert_eq!(status["pause"]["paused"], false);

        // Creating manual pause sentinel flips pause state cleanly.
        fs::write(state.join("ml.paused"), "1").unwrap();
        let paused = collect_status(&cfg).unwrap();
        assert_eq!(paused["pause"]["paused"], true);
        assert_eq!(paused["pause"]["reason"], "manual_pause");
        let _ = fs::remove_dir_all(state);
    }
}
