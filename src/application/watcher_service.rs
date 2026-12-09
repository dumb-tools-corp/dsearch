use crate::application::resources::{
    apply_background_priority, emit_daemon_event, unix_now, write_daemon_state, DaemonRuntimeState,
};
use crate::application::sync_service::{rewrite_compat_from_db, trim_process_heap, SyncService};
use crate::config::AppConfig;
use crate::error::Result;
use crate::ipc;
use crate::ports::repository::IndexRepository;
use crate::ports::watcher::{FsChangeEvent, FsWatcher};
use serde_json::json;
use std::collections::HashSet;
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

pub struct WatcherService<'a> {
    cfg: &'a AppConfig,
    repo: &'a dyn IndexRepository,
    sync_service: &'a SyncService<'a>,
    watcher: &'a mut dyn FsWatcher,
    spawn_images: bool,
}

impl<'a> WatcherService<'a> {
    pub fn new(
        cfg: &'a AppConfig,
        repo: &'a dyn IndexRepository,
        sync_service: &'a SyncService<'a>,
        watcher: &'a mut dyn FsWatcher,
        spawn_images: bool,
    ) -> Self {
        Self {
            cfg,
            repo,
            sync_service,
            watcher,
            spawn_images,
        }
    }

    pub fn serve_forever(&mut self, running: Arc<AtomicBool>) -> Result<()> {
        apply_background_priority(
            self.cfg.settings.resources.nice_level,
            self.cfg.settings.resources.ionice_idle,
        );
        fs::create_dir_all(&self.cfg.state_dir)?;
        let pid = std::process::id();
        let started_at = unix_now();
        let _ = fs::write(&self.cfg.daemon_pid_path, pid.to_string());

        let mut models_unloaded_total: u64 = 0;
        let snapshot = ipc::new_snapshot();
        let snapshot_for_state = Arc::clone(&snapshot);
        let write_state = |unloaded: u64| {
            let guard = self.sync_service.heavy_ml_guard();
            let state = DaemonRuntimeState {
                pid,
                started_at,
                last_heartbeat: unix_now(),
                paused: guard.paused,
                pause_reason: guard.reason.clone(),
                active_workers: self.sync_service.active_workers(),
                max_workers: self.cfg.settings.resources.max_workers,
                model_idle_timeout_seconds: self.cfg.settings.resources.model_idle_timeout_seconds,
                models_unloaded_total: unloaded,
            };
            write_daemon_state(&self.cfg.daemon_state_path, &state);
            if let Ok(mut slot) = snapshot_for_state.lock() {
                *slot = json!({ "state": state, "guard": guard });
            }
        };
        write_state(models_unloaded_total);

        // Serve the same snapshot over the local status channel so frontends
        // can read fresh queue/heartbeat state without polling files.
        let ipc_shutdown = Arc::new(AtomicBool::new(false));
        {
            let state_dir = self.cfg.state_dir.clone();
            let snapshot = Arc::clone(&snapshot);
            let shutdown = Arc::clone(&ipc_shutdown);
            std::thread::Builder::new()
                .name("dsearch-status-ipc".into())
                .spawn(move || ipc::serve_status(state_dir, snapshot, shutdown))
                .ok();
        }

        // Initial startup sync ensures DB & inode_map match disk without
        // hashing every unchanged file on disk.
        self.sync_service.sync_fast(self.spawn_images)?;
        trim_process_heap();
        let mut last_reconcile_at = Instant::now();
        let mut last_maintenance_at = Instant::now();
        let debounce_window = Duration::from_millis(self.cfg.settings.watch.debounce_ms);
        let reconcile_interval =
            Duration::from_secs(self.cfg.settings.watch.reconcile_interval_seconds);
        let maintenance_interval = Duration::from_secs(5);

        let mut pending_renames: Vec<(PathBuf, PathBuf, bool)> = Vec::new();
        let mut pending_deletes: HashSet<(PathBuf, bool)> = HashSet::new();
        let mut has_dirty = false;
        let mut last_event_at: Option<Instant> = None;
        let mut inotify_limit_notified = false;
        if self.watcher.take_watch_limit_hit() {
            inotify_limit_notified = true;
            emit_daemon_event(
                &self.cfg.state_dir,
                "inotify_limit",
                "dsearch inotify watch limit hit",
                "Increase fs.inotify.max_user_watches (run `dsearch doctor`)",
                "critical",
            );
        }

        while running.load(Ordering::SeqCst) {
            let events = self
                .watcher
                .poll_events(self.cfg.settings.watch.poll_interval_ms as i32)?;

            if !inotify_limit_notified && self.watcher.take_watch_limit_hit() {
                inotify_limit_notified = true;
                emit_daemon_event(
                    &self.cfg.state_dir,
                    "inotify_limit",
                    "dsearch inotify watch limit hit",
                    "Increase fs.inotify.max_user_watches (run `dsearch doctor`)",
                    "critical",
                );
            }

            if last_maintenance_at.elapsed() >= maintenance_interval {
                let unloaded = self.sync_service.unload_idle_models() as u64;
                models_unloaded_total = models_unloaded_total.saturating_add(unloaded);
                write_state(models_unloaded_total);
                last_maintenance_at = Instant::now();
            }

            // inotify is a fast path, not a source of truth. Reconcile periodically to
            // recover from queue overflow, missed events, unavailable roots at startup,
            // and directories created while the daemon was not watching them.
            if last_reconcile_at.elapsed() >= reconcile_interval {
                self.watcher.reconcile_watches();
                self.sync_service.sync(self.spawn_images)?;
                trim_process_heap();
                last_reconcile_at = Instant::now();
            }
            if !events.is_empty() {
                last_event_at = Some(Instant::now());
                for ev in events {
                    match ev {
                        FsChangeEvent::Renamed {
                            old_path,
                            new_path,
                            is_dir,
                        } => {
                            pending_renames.push((old_path, new_path, is_dir));
                        }
                        FsChangeEvent::Deleted { path, is_dir } => {
                            pending_deletes.insert((path, is_dir));
                        }
                        FsChangeEvent::Modified | FsChangeEvent::Overflow => {
                            has_dirty = true;
                        }
                    }
                }
            }

            let ready = last_event_at
                .map(|t| t.elapsed() >= debounce_window)
                .unwrap_or(false)
                && !self.watcher.has_pending_cookies();

            if ready && (!pending_renames.is_empty() || !pending_deletes.is_empty() || has_dirty) {
                let mut mutated = false;

                for (target, is_dir) in pending_deletes.drain() {
                    let p_str = target.to_string_lossy();
                    if self.repo.delete_path(&p_str, is_dir)? > 0 {
                        mutated = true;
                    }
                }

                for (old_p, new_p, is_dir) in pending_renames.drain(..) {
                    let old_s = old_p.to_string_lossy();
                    let new_s = new_p.to_string_lossy();
                    if self.repo.rename_path(&old_s, &new_s, is_dir)? > 0 {
                        mutated = true;
                    }
                }

                if has_dirty || mutated {
                    // `sync_fast` updates filename TF-IDF weights for renamed files, indexes created/modified
                    // files, rebuilds sparse IDF/postings if needed, and updates `file-index.txt` + `index.rev`
                    // without re-hashing unchanged files on every filesystem event.
                    self.sync_service.sync_fast(self.spawn_images)?;
                    trim_process_heap();
                } else {
                    rewrite_compat_from_db(&self.cfg.cache_txt, &self.cfg.rev_file, self.repo)?;
                }

                has_dirty = false;
                last_event_at = None;
            }
        }

        ipc_shutdown.store(true, Ordering::SeqCst);
        // Unblock the server if it is waiting for a client.
        ipc::wake(&self.cfg.state_dir);
        let _ = fs::remove_file(&self.cfg.daemon_pid_path);
        Ok(())
    }
}
