module app

import os
import time
import config
import fs
import ml
import store

// Ultra-thin resident daemon: owns ONLY the inotify fd, debounce/reconcile timers,
// and runtime heartbeat files. All SQLite, extraction, and ONNX ML run in
// short-lived worker subprocesses so the kernel reclaims 100% of worker RAM on exit.
pub struct WatcherService {
pub mut:
	cfg          &config.AppConfig
	watcher      &fs.LinuxInotifyWatcher
	spawn_images bool
}

const image_drain_batch_limit = 8
const max_targeted_paths_batch = 64

fn spawn_sync_worker(spawn_images bool, verify bool, recover bool, paths_file string) !&os.Process {
	mut args := ['sync', '--quiet']
	if verify {
		args << '--verify'
	}
	if recover {
		args << '--recover'
	}
	if !spawn_images {
		args << '--no-images'
	}
	if paths_file.len > 0 {
		args << '--paths-file'
		args << paths_file
	}
	mut proc := os.new_process(os.executable())
	proc.set_args(args)
	proc.run()
	return proc
}

fn spawn_image_worker(limit int) !&os.Process {
	mut proc := os.new_process(os.executable())
	proc.set_args(['sync', '--quiet', '--images-only', '--limit', '${limit}'])
	proc.run()
	return proc
}

fn config_mtime_ns(path string) i64 {
	if st := fs.stat_file_entry(path) {
		return st.mtime
	}
	return 0
}

pub fn (mut w WatcherService) serve_forever() ! {
	os.mkdir_all(w.cfg.state_dir)!
	pid := u32(os.getpid())
	started_at := unix_now()
	os.write_file(w.cfg.daemon_pid_path, '${pid}') or {}
	// Start warm Unix-socket query server on a background thread for <15ms hybrid search.
	query_thread := spawn serve_query_socket(w.cfg)

	write_state := fn [w, pid, started_at] (active int) ResourceGuardStatus {
		guard := evaluate_heavy_ml_pause(&w.cfg.settings.resources, w.cfg.state_dir)
		write_daemon_state(w.cfg.daemon_state_path, &DaemonRuntimeState{
			pid:            pid
			started_at:     started_at
			last_heartbeat: unix_now()
			paused:         guard.paused
			pause_reason:   guard.reason
			active_workers: active
		})
		return guard
	}
	mut was_paused := write_state(0).paused

	now0 := time.now().unix_milli()
	mut last_reconcile_ms, mut last_maint_ms := now0, now0
	mut debounce_ms := i64(w.cfg.settings.watch.debounce_ms)
	mut reconcile_ms := i64(w.cfg.settings.watch.reconcile_interval_seconds) * 1000
	mut cfg_mtime := config_mtime_ns(w.cfg.config_path)
	startup_sync_at_ms := now0 + 4_000
	mut next_queue_check_ms := startup_sync_at_ms + 2_000

	mut startup_pending, mut has_dirty, mut dirty_full, mut queued_full, mut notified_limit := true, false, false, false, false
	mut dirty_paths := map[string]bool{}
	mut last_event_ms := i64(0)
	mut last_drain_pending := -1
	mut worker := &os.Process(unsafe { nil })
	mut worker_running := false

	for daemon_is_running() {
		ev := w.watcher.poll_events(int(w.cfg.settings.watch.poll_interval_ms))!
		if !notified_limit && w.watcher.take_watch_limit_hit() {
			notified_limit = true
			emit_daemon_event(w.cfg.state_dir, 'inotify_limit', 'dsearch inotify watch limit hit',
				'Increase fs.inotify.max_user_watches (run `dsearch doctor`)', 'critical')
		}
		now_ms := time.now().unix_milli()
		if worker_running && worker != unsafe { nil } && !worker.is_alive() {
			worker.wait()
			worker.close()
			worker = unsafe { nil }
			worker_running = false
			was_paused = write_state(0).paused
			trim_process_heap()
			if last_drain_pending >= 0 {
				after := store.query_pending_work(w.cfg.db_path, ml.text_model_id)
				if after.total() < last_drain_pending {
					next_queue_check_ms = now_ms + 1_500
				} else {
					next_queue_check_ms = now_ms + 60_000
				}
				last_drain_pending = -1
			} else {
				next_queue_check_ms = now_ms + 1_500
			}
		}

		if now_ms - last_maint_ms >= 5_000 {
			// Hot-reload config.toml if modified on disk.
			cur_cfg_mtime := config_mtime_ns(w.cfg.config_path)
			if cur_cfg_mtime != cfg_mtime {
				cfg_mtime = cur_cfg_mtime
				if reloaded := config.load_config() {
					w.cfg.settings = reloaded.settings
					w.cfg.search_roots = reloaded.search_roots
					debounce_ms = i64(reloaded.settings.watch.debounce_ms)
					reconcile_ms = i64(reloaded.settings.watch.reconcile_interval_seconds) * 1000
					w.watcher.reload_config(reloaded.search_roots, reloaded.settings.search.excluded_directories,
						reloaded.settings.search.excluded_extensions, reloaded.settings.search.include_hidden,
						reloaded.settings.search.scan_max_depth)
					queued_full = true
				}
			}
			guard := write_state(if worker_running { 1 } else { 0 })
			if was_paused && !guard.paused {
				next_queue_check_ms = now_ms
			}
			was_paused = guard.paused
			last_maint_ms = now_ms
		}
		if ev.dirty {
			last_event_ms = now_ms
			has_dirty = true
			if ev.full_rescan {
				dirty_full = true
				dirty_paths.clear()
			} else if !dirty_full {
				for p in ev.paths {
					dirty_paths[p] = true
				}
				if dirty_paths.len > max_targeted_paths_batch {
					dirty_full = true
					dirty_paths.clear()
				}
			}
		}
		if now_ms - last_reconcile_ms >= reconcile_ms {
			w.watcher.reconcile_watches()
			queued_full = true
			last_reconcile_ms = now_ms
		}

		if !worker_running {
			mut do_spawn, mut verify, mut do_recover, mut label, mut paths_file := false, false, false, '', ''
			if startup_pending && now_ms >= startup_sync_at_ms {
				startup_pending, has_dirty, dirty_full, last_event_ms = false, false, false, 0
				dirty_paths.clear()
				do_spawn, verify, do_recover, label = true, false, true, 'startup'
			} else if queued_full {
				queued_full, has_dirty, dirty_full, last_event_ms = false, false, false, 0
				dirty_paths.clear()
				do_spawn, verify, do_recover, label = true, true, false, 'reconcile'
			} else if has_dirty && last_event_ms > 0 && (now_ms - last_event_ms) >= debounce_ms {
				use_targeted := !dirty_full && dirty_paths.len > 0 && dirty_paths.len <= max_targeted_paths_batch
				if use_targeted {
					tmp_p := os.join_path(w.cfg.state_dir, 'dirty-paths-${now_ms}.txt')
					mut list := []string{cap: dirty_paths.len}
					for p, _ in dirty_paths {
						list << p
					}
					mut wrote_ok := true
					os.write_file(tmp_p, list.join('\n') + '\n') or { wrote_ok = false }
					if wrote_ok {
						paths_file = tmp_p
					}
				}
				has_dirty, dirty_full, last_event_ms = false, false, 0
				dirty_paths.clear()
				do_spawn, verify, do_recover, label = true, false, false, if paths_file.len > 0 {
					'targeted'
				} else {
					'incremental'
				}
			}
			if do_spawn {
				if p := spawn_sync_worker(w.spawn_images, verify, do_recover, paths_file) {
					worker = p
					worker_running = true
					last_drain_pending = -1
					was_paused = write_state(1).paused
				} else {
					if paths_file.len > 0 {
						os.rm(paths_file) or {}
					}
					eprintln('dsearch: failed to spawn ${label} sync worker: ${err}')
				}
			} else if !startup_pending && now_ms >= next_queue_check_ms {
				guard := evaluate_heavy_ml_pause(&w.cfg.settings.resources, w.cfg.state_dir)
				was_paused = guard.paused
				q := store.query_pending_work(w.cfg.db_path, ml.text_model_id)
				needs_sync_drain := q.pdf_pending > 0 || (q.text_embed_pending > 0 && !guard.paused)
				needs_img_drain := w.spawn_images && w.cfg.settings.indexing.images.enabled
					&& !guard.paused && (q.image_pending > 0 || q.image_embed_pending > 0)
				if needs_sync_drain {
					if p := spawn_sync_worker(w.spawn_images, false, false, '') {
						worker = p
						worker_running = true
						last_drain_pending = q.total()
						was_paused = write_state(1).paused
					} else {
						eprintln('dsearch: failed to spawn queue-drain sync worker: ${err}')
						next_queue_check_ms = now_ms + 30_000
					}
				} else if needs_img_drain {
					if p := spawn_image_worker(image_drain_batch_limit) {
						worker = p
						worker_running = true
						last_drain_pending = q.total()
						was_paused = write_state(1).paused
					} else {
						eprintln('dsearch: failed to spawn image queue worker: ${err}')
						next_queue_check_ms = now_ms + 30_000
					}
				} else {
					next_queue_check_ms = now_ms + 10_000
				}
			}
		}
	}

	if worker_running && worker != unsafe { nil } {
		worker.signal_term()
		worker.wait()
		worker.close()
	}
	query_thread.wait()
	os.rm(w.cfg.daemon_pid_path) or {}
}
