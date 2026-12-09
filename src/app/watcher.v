module app

import os
import time
import config
import store
import fs

pub struct WatcherService {
pub mut:
	cfg          &config.AppConfig
	repo         &store.SqliteIndexRepository
	sync_service &SyncService
	watcher      &fs.LinuxInotifyWatcher
	spawn_images bool
}

struct RenameOp {
	old_path string
	new_path string
	is_dir   bool
}

struct DeleteOp {
	path   string
	is_dir bool
}

pub fn (mut w WatcherService) serve_forever() ! {
	apply_background_priority(w.cfg.settings.resources.nice_level, w.cfg.settings.resources.ionice_idle)
	os.mkdir_all(w.cfg.state_dir)!
	pid := u32(os.getpid())
	started_at := unix_now()
	os.write_file(w.cfg.daemon_pid_path, '${pid}') or {}

	mut models_unloaded_total := u64(0)
	write_state := fn [w, pid, started_at] (unloaded u64) {
		guard := w.sync_service.heavy_ml_guard()
		write_daemon_state(w.cfg.daemon_state_path, &DaemonRuntimeState{
			pid: pid
			started_at: started_at
			last_heartbeat: unix_now()
			paused: guard.paused
			pause_reason: guard.reason
			active_workers: 0
			max_workers: w.cfg.settings.resources.max_workers
			model_idle_timeout_seconds: w.cfg.settings.resources.model_idle_timeout_seconds
			models_unloaded_total: unloaded
		})
	}
	write_state(models_unloaded_total)
	w.repo.recover_interrupted_jobs() or {}

	w.sync_service.sync_fast(w.spawn_images)!
	models_unloaded_total += u64(w.sync_service.unload_idle_models())
	write_state(models_unloaded_total)
	trim_process_heap()

	mut last_reconcile_ms := time.now().unix_milli()
	mut last_maint_ms := time.now().unix_milli()
	debounce_ms := i64(w.cfg.settings.watch.debounce_ms)
	reconcile_ms := i64(w.cfg.settings.watch.reconcile_interval_seconds) * 1000
	maint_ms := i64(5_000)

	mut pending_renames := []RenameOp{}
	mut pending_deletes := map[string]DeleteOp{}
	mut has_dirty := false
	mut last_event_ms := i64(0)
	mut notified_limit := false

	if w.watcher.take_watch_limit_hit() {
		notified_limit = true
		emit_daemon_event(w.cfg.state_dir, 'inotify_limit', 'dsearch inotify watch limit hit',
			'Increase fs.inotify.max_user_watches (run `dsearch doctor`)', 'critical')
	}

	for daemon_is_running() {
		events := w.watcher.poll_events(int(w.cfg.settings.watch.poll_interval_ms))!
		if !notified_limit && w.watcher.take_watch_limit_hit() {
			notified_limit = true
			emit_daemon_event(w.cfg.state_dir, 'inotify_limit', 'dsearch inotify watch limit hit',
				'Increase fs.inotify.max_user_watches (run `dsearch doctor`)', 'critical')
		}

		now_ms := time.now().unix_milli()
		if now_ms - last_maint_ms >= maint_ms {
			models_unloaded_total += u64(w.sync_service.unload_idle_models())
			write_state(models_unloaded_total)
			last_maint_ms = now_ms
		}

		if now_ms - last_reconcile_ms >= reconcile_ms {
			w.watcher.reconcile_watches()
			w.sync_service.sync(w.spawn_images)!
			trim_process_heap()
			last_reconcile_ms = time.now().unix_milli()
		}

		if events.len > 0 {
			last_event_ms = now_ms
			for ev in events {
				match ev.kind {
					.renamed {
						pending_renames << RenameOp{
							old_path: ev.old_path
							new_path: ev.new_path
							is_dir: ev.is_dir
						}
					}
					.deleted {
						pending_deletes[ev.path] = DeleteOp{
							path: ev.path
							is_dir: ev.is_dir
						}
					}
					.modified, .overflow {
						has_dirty = true
					}
				}
			}
		}

		ready := last_event_ms > 0 && (now_ms - last_event_ms) >= debounce_ms
			&& !w.watcher.has_pending_cookies()
		if ready && (pending_renames.len > 0 || pending_deletes.len > 0 || has_dirty) {
			mut mutated := false
			for _, del in pending_deletes {
				if (w.repo.delete_path(del.path, del.is_dir)!) > 0 {
					mutated = true
				}
			}
			pending_deletes.clear()

			for ren in pending_renames {
				if (w.repo.rename_path(ren.old_path, ren.new_path, ren.is_dir)!) > 0 {
					mutated = true
				}
			}
			pending_renames.clear()

			if has_dirty || mutated {
				w.sync_service.sync_fast(w.spawn_images)!
				trim_process_heap()
			} else {
				rewrite_compat_from_db(w.cfg.cache_txt, w.cfg.rev_file, w.repo)!
			}
			has_dirty = false
			last_event_ms = 0
		}
	}

	os.rm(w.cfg.daemon_pid_path) or {}
}
