use crate::error::Result;
use crate::ports::watcher::{FsChangeEvent, FsWatcher};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::thread;
use std::time::{Duration, Instant, UNIX_EPOCH};
use walkdir::WalkDir;

/// Full-tree rescans are expensive, so the polling watcher only diffs the
/// roots at this interval even though `poll_events` is called more often.
const SCAN_INTERVAL: Duration = Duration::from_secs(30);

#[derive(Clone, PartialEq, Eq)]
struct Stamp {
    mtime: i64,
    size: u64,
    is_dir: bool,
}

/// Cross-platform fallback watcher that diffs periodic directory snapshots.
/// Renames appear as a delete plus a create, which the sync layer handles.
pub struct PollingWatcher {
    roots: Vec<PathBuf>,
    excluded_directories: HashSet<String>,
    include_hidden: bool,
    max_depth: usize,
    snapshot: HashMap<PathBuf, Stamp>,
    last_scan: Instant,
}

impl PollingWatcher {
    pub fn new(
        roots: Vec<PathBuf>,
        excluded_directories: Vec<String>,
        include_hidden: bool,
        max_depth: usize,
    ) -> Self {
        let mut watcher = Self {
            roots,
            excluded_directories: excluded_directories.into_iter().collect(),
            include_hidden,
            max_depth,
            snapshot: HashMap::new(),
            last_scan: Instant::now(),
        };
        watcher.snapshot = watcher.scan();
        watcher
    }

    fn scan(&self) -> HashMap<PathBuf, Stamp> {
        let mut out = HashMap::new();
        let excluded = self.excluded_directories.clone();
        let include_hidden = self.include_hidden;
        for root in &self.roots {
            if !root.is_dir() {
                continue;
            }
            let excluded = excluded.clone();
            let walker = WalkDir::new(root)
                .max_depth(self.max_depth)
                .follow_links(false)
                .into_iter()
                .filter_entry(move |entry| {
                    if entry.depth() == 0 {
                        return true;
                    }
                    let name = entry.file_name().to_str().unwrap_or("");
                    !name.is_empty()
                        && (include_hidden || !name.starts_with('.'))
                        && !excluded.contains(name)
                });
            for entry in walker.flatten() {
                if entry.depth() == 0 {
                    continue;
                }
                let Ok(meta) = entry.metadata() else {
                    continue;
                };
                let mtime = meta
                    .modified()
                    .ok()
                    .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
                    .map(|duration| duration.as_nanos().min(i64::MAX as u128) as i64)
                    .unwrap_or(0);
                let is_dir = meta.is_dir();
                out.insert(
                    entry.into_path(),
                    Stamp {
                        mtime,
                        size: if is_dir { 0 } else { meta.len() },
                        is_dir,
                    },
                );
            }
        }
        out
    }
}

impl FsWatcher for PollingWatcher {
    fn poll_events(&mut self, timeout_ms: i32) -> Result<Vec<FsChangeEvent>> {
        thread::sleep(Duration::from_millis(timeout_ms.max(0) as u64));
        if self.last_scan.elapsed() < SCAN_INTERVAL {
            return Ok(Vec::new());
        }

        let current = self.scan();
        let mut events = Vec::new();
        for (path, stamp) in &current {
            if self.snapshot.get(path) != Some(stamp) {
                events.push(FsChangeEvent::Modified);
            }
        }
        for (path, stamp) in &self.snapshot {
            if !current.contains_key(path) {
                events.push(FsChangeEvent::Deleted {
                    path: path.clone(),
                    is_dir: stamp.is_dir,
                });
            }
        }
        self.snapshot = current;
        self.last_scan = Instant::now();
        Ok(events)
    }

    fn has_pending_cookies(&self) -> bool {
        false
    }

    fn take_watch_limit_hit(&mut self) -> bool {
        false
    }

    fn reconcile_watches(&mut self) {}
}
