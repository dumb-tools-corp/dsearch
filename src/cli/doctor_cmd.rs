use crate::adapters::sqlite::repo::SqliteIndexRepository;
use crate::application::resources::is_pid_alive;
use crate::config::AppConfig;
use crate::error::Result;
use clap::Args;
use rusqlite::Connection;
use serde_json::{json, Value};
use std::env;
use std::fs;
use std::path::Path;
use walkdir::WalkDir;

const RECOMMENDED_INOTIFY_WATCHES: u64 = 65_536;

#[derive(Args, Debug, Default)]
pub struct DoctorArgs {
    /// Apply safe local fixes (create state/model dirs, clean stale locks/jobs)
    #[arg(long)]
    pub fix: bool,
}

fn command_available(name: &str) -> bool {
    env::var_os("PATH")
        .map(|paths| env::split_paths(&paths).any(|dir| dir.join(name).is_file()))
        .unwrap_or(false)
}

fn directory_bytes(path: &Path) -> u64 {
    if !path.exists() {
        return 0;
    }
    WalkDir::new(path)
        .follow_links(false)
        .into_iter()
        .filter_map(|entry| entry.ok())
        .filter_map(|entry| entry.metadata().ok())
        .filter(|metadata| metadata.is_file())
        .map(|metadata| metadata.len())
        .sum()
}

fn memory_available_bytes() -> Option<u64> {
    let contents = fs::read_to_string("/proc/meminfo").ok()?;
    contents.lines().find_map(|line| {
        let value = line
            .strip_prefix("MemAvailable:")?
            .split_whitespace()
            .next()?;
        value.parse::<u64>().ok().map(|kib| kib * 1024)
    })
}

fn read_inotify_max_watches() -> Option<u64> {
    fs::read_to_string("/proc/sys/fs/inotify/max_user_watches")
        .ok()?
        .trim()
        .parse::<u64>()
        .ok()
}

fn check_and_fix_stale_pid(
    path: &Path,
    label: &str,
    fix: bool,
    fixes: &mut Vec<String>,
) -> (bool, String) {
    if !path.is_file() {
        return (true, "no stale lock file".into());
    }
    let raw = fs::read_to_string(path).unwrap_or_default();
    let pid = raw.trim().parse::<i32>().ok();
    if let Some(pid) = pid {
        if is_pid_alive(pid) {
            return (true, format!("active process pid={pid}"));
        }
    }
    if fix && fs::remove_file(path).is_ok() {
        fixes.push(format!(
            "removed stale {label} lock file {}",
            path.display()
        ));
        return (true, "removed stale lock file".into());
    }
    (
        false,
        format!(
            "stale lock file {} (process not running); rerun with `dsearch doctor --fix`",
            path.display()
        ),
    )
}

pub fn build_report(args: &DoctorArgs, cfg: &AppConfig) -> Result<Value> {
    let mut checks = Vec::new();
    let mut fixes_applied: Vec<String> = Vec::new();
    let mut manual_actions: Vec<String> = Vec::new();
    let mut check = |name: &str, ok: bool, detail: String| {
        checks.push(json!({"name": name, "ok": ok, "detail": detail}));
    };

    // Safe directory creation under --fix
    if args.fix {
        if !cfg.state_dir.is_dir() && fs::create_dir_all(&cfg.state_dir).is_ok() {
            fixes_applied.push(format!("created state_dir {}", cfg.state_dir.display()));
        }
        if !cfg.models_dir.is_dir() && fs::create_dir_all(&cfg.models_dir).is_ok() {
            fixes_applied.push(format!("created models_dir {}", cfg.models_dir.display()));
        }
    }

    // 1. Kernel inotify watches check
    match read_inotify_max_watches() {
        Some(watches) => {
            let ok = watches >= RECOMMENDED_INOTIFY_WATCHES;
            if !ok {
                manual_actions.push(
                    "Increase inotify watches: sudo sysctl -w fs.inotify.max_user_watches=524288"
                        .into(),
                );
            }
            check(
                "system:inotify-watches",
                ok,
                if ok {
                    format!("fs.inotify.max_user_watches={watches} (recommended >= {RECOMMENDED_INOTIFY_WATCHES})")
                } else {
                    format!(
                        "fs.inotify.max_user_watches={watches} is below recommended {RECOMMENDED_INOTIFY_WATCHES}; large workspaces may miss events"
                    )
                },
            );
        }
        None => {
            check(
                "system:inotify-watches",
                false,
                "could not read /proc/sys/fs/inotify/max_user_watches".into(),
            );
        }
    }

    // 2. External PDF & handwritten-note dependencies
    for binary in ["pdfinfo", "pdftotext", "pdftoppm"] {
        let available = command_available(binary);
        check(
            &format!("dependency:{binary}"),
            available,
            if available {
                "found in PATH".into()
            } else {
                "missing from PATH; PDF indexing/previews will be unavailable".into()
            },
        );
    }
    {
        let bin = cfg.settings.indexing.notes.binary.trim();
        let resolved = crate::config::resolve_executable(bin);
        let available = resolved.is_some();
        check(
            "dependency:scrvn2write",
            available || !cfg.settings.indexing.notes.enabled,
            if let Some(p) = resolved {
                format!(
                    "found at {} (handwritten notes {:?} indexing & OCR {})",
                    p.display(),
                    cfg.settings.indexing.notes.extensions,
                    if cfg.settings.indexing.notes.enabled {
                        "enabled"
                    } else {
                        "disabled in config"
                    }
                )
            } else {
                format!(
                    "missing ('{bin}'); install via `make -C ~/Projects/scrvn2write install` or disable with `dsearch config set indexing.notes.enabled false`"
                )
            },
        );
    }

    // 3. Model files check (OCR, Handwriting OCR, Texo, embeddings)
    let printed_base = {
        let p = Path::new(&cfg.settings.models.ocr_printed);
        if p.is_absolute() {
            p.to_path_buf()
        } else {
            cfg.models_dir.join(p)
        }
    };
    let hw_base = {
        let p = Path::new(&cfg.settings.models.ocr_handwriting);
        if p.is_absolute() {
            p.to_path_buf()
        } else {
            cfg.models_dir.join(p)
        }
    };
    let det = printed_base.join("det/inference.onnx");
    let rec = printed_base.join("rec/inference.onnx");
    let hw_rec = hw_base.join("rec/inference.onnx");
    let texo = cfg.models_dir.join("texo-distill-f16.gguf");

    check(
        "model:ppocr-detector",
        det.is_file(),
        det.display().to_string(),
    );
    check(
        "model:ppocr-recognizer",
        rec.is_file(),
        rec.display().to_string(),
    );
    check(
        "model:ppocr-handwriting",
        hw_rec.is_file() || !cfg.settings.indexing.notes.enabled,
        if hw_rec.is_file() {
            format!("{} (PP-OCRv5 mobile handwriting OCR)", hw_rec.display())
        } else {
            format!(
                "missing {} (falling back to printed PP-OCR; run scripts/install-models.sh to install)",
                hw_rec.display()
            )
        },
    );
    check("model:texo", texo.is_file(), texo.display().to_string());

    let embedding_dir = cfg.models_dir.join("embeddings/fastembed");
    let embedding_bytes = directory_bytes(&embedding_dir);
    if cfg.embeddings_enabled {
        check(
            "models:embedding-cache",
            embedding_bytes > 0,
            if embedding_bytes > 0 {
                format!("{} bytes in {}", embedding_bytes, embedding_dir.display())
            } else {
                format!(
                    "semantic indexing is enabled, but no model cache exists yet at {}",
                    embedding_dir.display()
                )
            },
        );
    } else {
        check(
            "models:embedding-cache",
            true,
            format!(
                "semantic indexing is disabled; no embedding cache required ({} bytes currently cached)",
                embedding_bytes
            ),
        );
    }

    // 4. Stale lock files
    let (img_lock_ok, img_lock_detail) = check_and_fix_stale_pid(
        &cfg.img_lock_path,
        "image-sync",
        args.fix,
        &mut fixes_applied,
    );
    check("worker:image-sync-lock", img_lock_ok, img_lock_detail);
    let (daemon_lock_ok, daemon_lock_detail) =
        check_and_fix_stale_pid(&cfg.daemon_pid_path, "daemon", args.fix, &mut fixes_applied);
    check("worker:daemon-lock", daemon_lock_ok, daemon_lock_detail);

    // 6. Database integrity, queues & stale job recovery
    let mut database = json!({"exists": cfg.db_path.is_file()});
    if cfg.db_path.is_file() {
        let _repo = SqliteIndexRepository::open(&cfg.db_path)?;
        let conn = Connection::open(&cfg.db_path)?;
        if args.fix {
            let recovered = conn
                .execute(
                    "UPDATE model_jobs SET status='queued', updated_at=unixepoch()
                     WHERE status='processing' AND updated_at < unixepoch() - 1800",
                    [],
                )
                .unwrap_or(0);
            if recovered > 0 {
                fixes_applied.push(format!("re-queued {recovered} stale processing model_jobs"));
            }
        }
        let integrity: String = conn.query_row("PRAGMA quick_check", [], |row| row.get(0))?;
        let queue: Value = {
            let mut stmt = conn.prepare(
                "SELECT status, COUNT(*) FROM model_jobs GROUP BY status ORDER BY status",
            )?;
            let rows = stmt.query_map([], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, u64>(1)?))
            })?;
            let mut counts = serde_json::Map::new();
            for row in rows {
                let (status, count) = row?;
                counts.insert(status, json!(count));
            }
            Value::Object(counts)
        };
        let (embedded_files, embedding_chunks): (Value, Value) = {
            let mut stmt = conn.prepare(
                "SELECT model_id || ':' || modality, COUNT(DISTINCT path), COUNT(*)
                 FROM embedding_vectors
                 GROUP BY model_id, modality",
            )?;
            let rows = stmt.query_map([], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, u64>(1)?,
                    row.get::<_, u64>(2)?,
                ))
            })?;
            let mut file_counts = serde_json::Map::new();
            let mut chunk_counts = serde_json::Map::new();
            for row in rows {
                let (model, files, chunks) = row?;
                file_counts.insert(model.clone(), json!(files));
                chunk_counts.insert(model, json!(chunks));
            }
            (Value::Object(file_counts), Value::Object(chunk_counts))
        };
        let worker_metrics: Vec<Value> = {
            let mut stmt = conn.prepare(
                "SELECT task, duration_ms, rss_bytes, items, created_at
                 FROM worker_metrics ORDER BY metric_id DESC LIMIT 10",
            )?;
            let rows = stmt.query_map([], |row| {
                Ok(json!({
                    "task": row.get::<_, String>(0)?,
                    "duration_ms": row.get::<_, u64>(1)?,
                    "rss_bytes": row.get::<_, u64>(2)?,
                    "items": row.get::<_, u64>(3)?,
                    "created_at": row.get::<_, i64>(4)?
                }))
            })?;
            rows.collect::<std::result::Result<Vec<_>, _>>()?
        };
        database = json!({
            "exists": true,
            "integrity": integrity.clone(),
            "queue": queue,
            "embeddings": embedded_files,
            "embedding_chunks": embedding_chunks,
            "recent_worker_metrics": worker_metrics
        });
        check("database:integrity", integrity == "ok", integrity);
    }

    let memory = memory_available_bytes();
    Ok(json!({
        "status": if checks.iter().all(|c| c["ok"].as_bool().unwrap_or(false)) { "ok" } else { "attention" },
        "state_dir": cfg.state_dir,
        "models_dir": cfg.models_dir,
        "database": database,
        "memory_available_bytes": memory,
        "inotify_max_user_watches": read_inotify_max_watches(),
        "inference_threads": cfg.inference_threads,
        "image_batch_size": cfg.image_batch_size,
        "pdf_page_limit": cfg.pdf_page_limit,
        "embeddings_enabled": cfg.embeddings_enabled,
        "fixes_applied": fixes_applied,
        "manual_actions": manual_actions,
        "checks": checks,
    }))
}

pub fn run(args: DoctorArgs, cfg: &AppConfig) -> Result<()> {
    let report = build_report(&args, cfg)?;
    println!("{}", serde_json::to_string_pretty(&report)?);
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::DsearchSettings;

    #[test]
    fn doctor_fix_initialises_token_manifest_and_cleans_stale_locks() {
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("dsearch-doctor-{nonce}"));
        let state = root.join("state");
        let models = root.join("models");
        fs::create_dir_all(&state).unwrap();
        // Write a stale PID that cannot exist.
        fs::write(state.join("image-sync.pid"), "99999999").unwrap();

        let cfg = AppConfig {
            config_path: state.join("config.toml"),
            state_dir: state.clone(),
            db_path: state.join("missing.db"),
            cache_txt: state.join("files.txt"),
            rev_file: state.join("rev"),
            img_lock_path: state.join("image-sync.pid"),
            daemon_pid_path: state.join("daemon.pid"),
            daemon_state_path: state.join("daemon-state.json"),
            models_dir: models.clone(),
            search_roots: Vec::new(),
            embeddings_enabled: false,
            inference_threads: 2,
            image_batch_size: 2,
            pdf_page_limit: 50,
            settings: DsearchSettings::default(),
        };

        let report = build_report(&DoctorArgs { fix: true }, &cfg).unwrap();
        assert!(models.is_dir());
        assert!(!state.join("image-sync.pid").exists());
        let fixes = report["fixes_applied"].as_array().unwrap();
        assert!(fixes.len() >= 2);
        let checks = report["checks"].as_array().unwrap();
        assert!(checks.iter().any(|c| c["name"] == "system:inotify-watches"));
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn doctor_reports_distinct_embedded_files_and_total_chunks() {
        use crate::adapters::sqlite::repo::SqliteIndexRepository;
        use crate::domain::document::EmbeddedChunk;
        use crate::ports::repository::IndexRepository;

        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!("dsearch-doctor-chunks-{nonce}"));
        let state = root.join("state");
        fs::create_dir_all(&state).unwrap();
        let db_path = state.join("index.db");
        let repo = SqliteIndexRepository::open(&db_path).unwrap();
        repo.replace_text_embeddings(
            "/tmp/book.pdf",
            "all-minilm-l6-v2-q",
            "text",
            &[
                EmbeddedChunk {
                    chunk_index: 0,
                    page_no: Some(1),
                    snippet: "page one".into(),
                    vector: vec![1.0, 0.0, 0.0],
                },
                EmbeddedChunk {
                    chunk_index: 1,
                    page_no: Some(2),
                    snippet: "page two".into(),
                    vector: vec![0.0, 1.0, 0.0],
                },
            ],
            "hash-book",
        )
        .unwrap();

        let cfg = AppConfig {
            config_path: state.join("config.toml"),
            state_dir: state.clone(),
            db_path,
            cache_txt: state.join("files.txt"),
            rev_file: state.join("rev"),
            img_lock_path: state.join("image-sync.pid"),
            daemon_pid_path: state.join("daemon.pid"),
            daemon_state_path: state.join("daemon-state.json"),
            models_dir: root.join("models"),
            search_roots: Vec::new(),
            embeddings_enabled: true,
            inference_threads: 2,
            image_batch_size: 2,
            pdf_page_limit: 50,
            settings: DsearchSettings::default(),
        };

        let report = build_report(&DoctorArgs { fix: false }, &cfg).unwrap();
        assert_eq!(report["database"]["embeddings"]["all-minilm-l6-v2-q:text"], 1);
        assert_eq!(
            report["database"]["embedding_chunks"]["all-minilm-l6-v2-q:text"],
            2
        );
        let _ = fs::remove_dir_all(root);
    }
}
