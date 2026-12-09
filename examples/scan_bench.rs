//! Scan/index performance probe.
//!
//! Run with:
//!   cargo run --release --example scan_bench
//!   BENCH_FILES=50000 BENCH_DIRS=500 cargo run --release --example scan_bench
//!
//! Optionally point it at a real index to time searches:
//!   DSEARCH_BENCH_CONFIG=%TEMP%\dsearch-demo\config.toml cargo run --release --example scan_bench

use dsearch::adapters::fs::scanner::WalkDirScanner;
use dsearch::ports::extractor::FileScanner;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use walkdir::WalkDir;

fn env_usize(name: &str, default: usize) -> usize {
    std::env::var(name)
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(default)
}

fn unique_root() -> PathBuf {
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    std::env::temp_dir().join(format!("dsearch-scan-bench-{}-{nanos}", std::process::id()))
}

fn create_tree(root: &Path, dirs: usize, files: usize) -> (usize, u64) {
    fs::create_dir_all(root).unwrap();
    let files_per_dir = (files / dirs.max(1)).max(1);
    let payload = b"dsearch benchmark payload\n".repeat(8);
    let mut total_bytes = 0u64;
    let mut created = 0usize;
    for d in 0..dirs {
        let dir = root.join(format!("dir{d:04}"));
        fs::create_dir_all(&dir).unwrap();
        for f in 0..files_per_dir {
            let path = dir.join(format!("file{f:05}.md"));
            fs::write(&path, &payload).unwrap();
            total_bytes += payload.len() as u64;
            created += 1;
        }
    }
    (created, total_bytes)
}

/// Replicates the pre-optimisation scanner: `walkdir` plus one file open per
/// entry to read the Windows file identity.
fn legacy_scan(root: &Path, max_depth: usize) -> (usize, Duration) {
    let started = Instant::now();
    let mut count = 0usize;
    for entry in WalkDir::new(root)
        .max_depth(max_depth)
        .follow_links(false)
        .into_iter()
        .flatten()
    {
        if entry.depth() == 0 {
            continue;
        }
        let Ok(meta) = entry.metadata() else {
            continue;
        };
        let _ = dsearch::platform::file_identity(entry.path(), &meta);
        count += 1;
    }
    (count, started.elapsed())
}

fn best_of<F: FnMut() -> usize>(runs: usize, mut f: F) -> Duration {
    let mut best = Duration::MAX;
    for _ in 0..runs {
        let started = Instant::now();
        let _ = f();
        best = best.min(started.elapsed());
    }
    best
}

fn bytes_per_sec(bytes: u64, elapsed: Duration) -> f64 {
    bytes as f64 / elapsed.as_secs_f64().max(1e-9) / (1024.0 * 1024.0)
}

fn main() {
    let files = env_usize("BENCH_FILES", 12_000);
    let dirs = env_usize("BENCH_DIRS", 120);
    let depth = env_usize("BENCH_DEPTH", 8);
    let keep_tree = std::env::var_os("BENCH_TREE").map(PathBuf::from);
    let skip_scan = std::env::var_os("BENCH_SKIP_SCAN").is_some();

    if !skip_scan {
        run_scan_bench(files, dirs, depth, keep_tree);
    }

    if let Ok(config) = std::env::var("DSEARCH_BENCH_CONFIG") {
        run_search_bench(&config);
    }
}

fn run_scan_bench(files: usize, dirs: usize, depth: usize, keep_tree: Option<PathBuf>) {
    println!("== scan benchmark ==");
    println!("files={files} dirs={dirs} depth={depth}");

    let keep = keep_tree.is_some();
    let root = keep_tree.unwrap_or_else(unique_root);
    let (created, total_bytes) = create_tree(&root, dirs, files);
    println!(
        "tree={} created {created} files ({:.1} MiB)",
        root.display(),
        total_bytes as f64 / (1024.0 * 1024.0)
    );

    let scanner = WalkDirScanner::new(vec![root.clone()], Vec::new(), Vec::new(), false, true);
    let mut last_count = 0usize;
    let current = best_of(3, || {
        let count = scanner.scan(depth, usize::MAX).len();
        last_count = count;
        count
    });
    println!(
        "current scanner (directory identity): {:?} ({:.0} files/s, {:.1} MiB/s) on {last_count} entries",
        current,
        created as f64 / current.as_secs_f64().max(1e-9),
        bytes_per_sec(total_bytes, current),
    );

    let legacy = best_of(2, || legacy_scan(&root, depth).0);
    println!(
        "legacy scanner (open per file):       {:?} ({:.0} files/s, {:.1} MiB/s)",
        legacy,
        created as f64 / legacy.as_secs_f64().max(1e-9),
        bytes_per_sec(total_bytes, legacy)
    );
    if legacy.as_secs_f64() > 0.0 && current.as_secs_f64() > 0.0 {
        println!(
            "scan speedup: {:.2}x",
            legacy.as_secs_f64() / current.as_secs_f64()
        );
    }

    #[cfg(windows)]
    {
        let started = Instant::now();
        let mut entries = 0usize;
        for d in 0..dirs {
            let dir = root.join(format!("dir{d:04}"));
            if let Some(map) = dsearch::platform::directory_entry_info(&dir) {
                entries += map.len();
            }
        }
        let elapsed = started.elapsed();
        println!(
            "directory enumeration only:           {:?} ({entries} entries, {:.0} entries/s)",
            elapsed,
            entries as f64 / elapsed.as_secs_f64().max(1e-9)
        );
    }

    if !keep {
        let _ = fs::remove_dir_all(&root);
    }

    {
        println!("\n== ipc status benchmark ==");
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::Arc;
        let state = unique_root();
        fs::create_dir_all(&state).unwrap();
        let snapshot = dsearch::ipc::new_snapshot();
        *snapshot.lock().unwrap() = serde_json::json!({
            "state": { "pid": 1, "paused": false, "active_workers": 2 },
            "guard": { "on_battery": false, "load_per_core": 0.1 }
        });
        let shutdown = Arc::new(AtomicBool::new(false));
        let server = {
            let state = state.clone();
            let snapshot = Arc::clone(&snapshot);
            let shutdown = Arc::clone(&shutdown);
            std::thread::spawn(move || dsearch::ipc::serve_status(state, snapshot, shutdown))
        };
        // Wait for the server to start listening.
        let mut ready = false;
        for _ in 0..100 {
            if dsearch::ipc::query_status(&state, Duration::from_millis(50)).is_some() {
                ready = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        if ready {
            let runs = 100;
            let mut samples = Vec::with_capacity(runs);
            let mut misses = 0usize;
            for _ in 0..runs {
                let started = Instant::now();
                if dsearch::ipc::query_status(&state, Duration::from_millis(250)).is_none() {
                    misses += 1;
                }
                samples.push(started.elapsed());
            }
            samples.sort();
            let avg = samples.iter().sum::<Duration>() / runs as u32;
            println!(
                "status query: avg={:?} p50={:?} p95={:?} misses={misses}/{runs}",
                avg,
                samples[runs / 2],
                samples[(runs * 95 / 100).min(runs - 1)]
            );
        } else {
            println!("status server did not start");
        }
        shutdown.store(true, Ordering::SeqCst);
        dsearch::ipc::wake(&state);
        let _ = server.is_finished();
        let _ = fs::remove_dir_all(&state);
    }
}

fn run_search_bench(config: &str) {
    println!("\n== search benchmark ==");
    if let Ok(cfg) = dsearch::config::AppConfig::load_from(PathBuf::from(config)) {
        let runs = 20u32;
        let started = Instant::now();
        for _ in 0..runs {
            let _ = dsearch::adapters::sqlite::repo::SqliteIndexRepository::open(&cfg.db_path);
        }
        let repo_open = started.elapsed() / runs;
        let started = Instant::now();
        for _ in 0..runs {
            let _ = dsearch::adapters::sqlite::knowledge::KnowledgeStore::open(&cfg.db_path);
        }
        let knowledge_open = started.elapsed() / runs;
        println!("open cost: repo={repo_open:?} knowledge={knowledge_open:?}");
    }
    match dsearch::api::Engine::load_from(PathBuf::from(config)) {
        Ok(engine) => {
            let query = std::env::var("DSEARCH_BENCH_QUERY").unwrap_or_else(|_| "rust".into());
            let runs = env_usize("BENCH_SEARCH_RUNS", 30);
            for _ in 0..5 {
                let _ = engine.search(&query, 20, false);
            }
            let mut samples = Vec::with_capacity(runs);
            for _ in 0..runs {
                let started = Instant::now();
                let _ = engine.search(&query, 20, false);
                samples.push(started.elapsed());
            }
            samples.sort();
            let avg = samples.iter().sum::<Duration>() / runs as u32;
            println!(
                "query {:?}: avg={:?} p50={:?} p95={:?}",
                query,
                avg,
                samples[runs / 2],
                samples[(runs * 95 / 100).min(runs - 1)]
            );
        }
        Err(error) => println!("cannot load {config}: {error}"),
    }
}
