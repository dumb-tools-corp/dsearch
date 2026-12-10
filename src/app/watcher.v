module app

import os
import time
import config
import fs

// Ultra-thin resident daemon: owns ONLY the inotify fd, debounce/reconcile timers,
// and runtime heartbeat files. All SQLite reads/writes, directory scans, PDF/OCR
// extraction, and ONNX Runtime ML run in short-lived worker subprocesses so the
// kernel reclaims 100% of worker RAM (Boehm GC, SQLite cache, ORT) on exit.
pub struct WatcherService {
pub mut:
	cfg          &config.AppConfig
	watcher      &fs.LinuxInotifyWatcher
	spawn_images bool
}

fn spawn_sync_worker(spawn_images bool, fast bool, recover bool) !&os.Process {
	exe := os.executable()
	mut args := ['index', 'sync', '--quiet']
	if fast {
		args << '--fast'
	}
	if recover {
		args << '--recover'
	}
	if !spawn_images {
		args << '--no-images'
	}
	mut proc := os.new_process(exe)
	proc.set_args(args)
	proc.run()
	return proc
}

pub fn (mut w WatcherService) serve_forever() ! {
	apply_background_priority(w.cfg.settings.resources.nice_level, w.cfg.settings.resources.ionice_idle)
	os.mkdir_all(w.cfg.state_dir)!
	pid := u32(os.getpid())
	started_at := unix_now()
	os.write_file(w.cfg.daemon_pid_path, '${pid}') or {}

	write_state := fn [w, pid, started_at] (active_workers int) {
		guard := evaluate_heavy_ml_pause(&w.cfg.settings.resources, w.cfg.state_dir)
		write_daemon_state(w.cfg.daemon_state_path, &DaemonRuntimeState{
			pid:                        pid
			started_at:                 started_at
			last_heartbeat:             unix_now()
			paused:                     guard.paused
			pause_reason:               guard.reason
			active_workers:             active_workers
			max_workers:                w.cfg.settings.resources.max_workers
			model_idle_timeout_seconds: w.cfg.settings.resources.model_idle_timeout_seconds
			models_unloaded_total:      0
		})
	}
	write_state(0)

	now0 := time.now().unix_milli()
	mut last_reconcile_ms := now0
	mut last_maint_ms := now0
	debounce_ms := i64(w.cfg.settings.watch.debounce_ms)
	reconcile_ms := i64(w.cfg.settings.watch.reconcile_interval_seconds) * 1000
	maint_ms := i64(5_000)

	// Delay the initial boot sync briefly so desktop login settles with minimal RAM contention.
	mut startup_sync_at_ms := now0 + i64(4_000)
	mut startup_sync_pending := true
	mut has_dirty := false
	mut queued_full_sync := false
	mut last_event_ms := i64(0)
	mut notified_limit := false

	mut worker := &os.Process(unsafe { nil })
	mut worker_running := false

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

		// Reap finished sync worker subprocess without blocking the inotify loop.
		if worker_running && worker != unsafe { nil } {
			if !worker.is_alive() {
				worker.wait()
				worker.close()
				worker = unsafe { nil }
				worker_running = false
				write_state(0)
				trim_process_heap()
			}
		}

		now_ms := time.now().unix_milli()
		if now_ms - last_maint_ms >= maint_ms {
			write_state(if worker_running { 1 } else { 0 })
			last_maint_ms = now_ms
		}

		if events.len > 0 {
			last_event_ms = now_ms
			has_dirty = true
		}

		if now_ms - last_reconcile_ms >= reconcile_ms {
			w.watcher.reconcile_watches()
			queued_full_sync = true
			last_reconcile_ms = now_ms
		}

		if !worker_running {
			if startup_sync_pending && now_ms >= startup_sync_at_ms {
				startup_sync_pending = false
				has_dirty = false
				last_event_ms = 0
				if p := spawn_sync_worker(w.spawn_images, true, true) {
					worker = p
					worker_running = true
					write_state(1)
				} else {
					eprintln('dsearch: failed to spawn startup sync worker: ${err}')
				}
			} else if queued_full_sync {
				queued_full_sync = false
				has_dirty = false
				last_event_ms = 0
				if p := spawn_sync_worker(w.spawn_images, false, false) {
					worker = p
					worker_running = true
					write_state(1)
				} else {
					eprintln('dsearch: failed to spawn reconcile sync worker: ${err}')
				}
			} else if has_dirty && last_event_ms > 0 && (now_ms - last_event_ms) >= debounce_ms
				&& !w.watcher.has_pending_cookies() {
				has_dirty = false
				last_event_ms = 0
				if p := spawn_sync_worker(w.spawn_images, true, false) {
					worker = p
					worker_running = true
					write_state(1)
				} else {
					eprintln('dsearch: failed to spawn incremental sync worker: ${err}')
				}
			}
		}
	}

	if worker_running && worker != unsafe { nil } {
		worker.signal_term()
		worker.wait()
		worker.close()
	}

	os.rm(w.cfg.daemon_pid_path) or {}
}
