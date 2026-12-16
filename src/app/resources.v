module app

import json2
import math
import os
import runtime
import time
import config

#include <sys/resource.h>
#include <sys/syscall.h>
#include <signal.h>
#include <unistd.h>
#include <malloc.h>
#include "@VMODROOT/src/app/daemon_sig.h"

fn C.setpriority(which int, who u32, prio int) int
fn C.syscall(number i64, ...) i64
fn C.kill(pid int, sig int) int
fn C.malloc_trim(pad u64) int
fn C.dsearch_install_stop_signals()
fn C.dsearch_daemon_is_running() int

pub fn install_stop_signals() {
	C.dsearch_install_stop_signals()
}

pub fn daemon_is_running() bool {
	return C.dsearch_daemon_is_running() != 0
}

pub fn apply_background_priority(nice_level int, ionice_idle bool) {
	clamped := if nice_level < 0 { 0 } else if nice_level > 19 { 19 } else { nice_level }
	C.setpriority(0, 0, clamped)
	if ionice_idle {
		C.syscall(i64(251), 1, 0, int(3 << 13)) // SYS_ioprio_set, IOPRIO_CLASS_IDLE
	}
}

pub fn trim_process_heap() {
	gc_collect()
	C.malloc_trim(0)
}

pub fn touch_daemon_heartbeat(state_path string, paused bool, reason string) {
	if mut st := read_daemon_state(state_path) {
		st.last_heartbeat = unix_now()
		st.paused = paused
		st.pause_reason = reason
		write_daemon_state(state_path, &st)
	}
}

pub fn is_pid_alive(pid int) bool {
	return pid > 0 && C.kill(pid, 0) == 0
}

pub fn unix_now() u64 {
	return u64(time.now().unix())
}

pub fn is_on_battery() bool {
	base := '/sys/class/power_supply'
	mut mains_online, mut bat_discharging := false, false
	for name in os.ls(base) or { return false } {
		p := os.join_path(base, name)
		kind := (os.read_file(os.join_path(p, 'type')) or { '' }).trim_space().to_lower()
		if kind in ['mains', 'usb']
			&& (os.read_file(os.join_path(p, 'online')) or { '' }).trim_space() == '1' {
			mains_online = true
		} else if kind == 'battery'
			&& (os.read_file(os.join_path(p, 'status')) or { '' }).trim_space().to_lower() == 'discharging' {
			bat_discharging = true
		}
	}
	return !mains_online && bat_discharging
}

pub fn current_load_per_core() ?f64 {
	fields := (os.read_file('/proc/loadavg') or { return none }).fields()
	if fields.len == 0 {
		return none
	}
	cores := f64(if runtime.nr_cpus() > 0 { runtime.nr_cpus() } else { 1 })
	return math.round((fields[0].f64() / cores) * 100.0) / 100.0
}

pub struct ResourceGuardStatus {
pub:
	paused        bool
	reason        string
	on_battery    bool
	has_load      bool
	load_per_core f64
}

pub fn evaluate_heavy_ml_pause(cfg &config.ResourceConfig, state_dir string) ResourceGuardStatus {
	on_bat := is_on_battery()
	load_opt := current_load_per_core()
	has_load := load_opt != none
	load := load_opt or { 0.0 }
	reason := if os.exists(os.join_path(state_dir, 'ml.paused')) {
		'manual_pause'
	} else if cfg.pause_on_battery && on_bat {
		'battery'
	} else if cfg.max_cpu_load_per_core > 0.0 && has_load && load > cfg.max_cpu_load_per_core {
		'high_cpu_load (${load:.2f} > ${cfg.max_cpu_load_per_core:.2f})'
	} else {
		''
	}
	return ResourceGuardStatus{
		paused:        reason.len > 0
		reason:        reason
		on_battery:    on_bat
		has_load:      has_load
		load_per_core: load
	}
}

pub struct DaemonRuntimeState {
pub mut:
	pid            u32
	started_at     u64
	last_heartbeat u64
	paused         bool
	pause_reason   string
	active_workers int
}

pub fn write_daemon_state(path string, state &DaemonRuntimeState) {
	parent := os.dir(path)
	if parent.len > 0 {
		os.mkdir_all(parent) or {}
	}
	tmp := '${path}.tmp'
	os.write_file(tmp, json2.encode(state, prettify: true)) or { return }
	os.mv(tmp, path) or {}
}

pub fn read_daemon_state(path string) ?DaemonRuntimeState {
	return json2.decode[DaemonRuntimeState](os.read_file(path) or { return none }) or { return none }
}

pub struct DaemonEvent {
pub mut:
	id        u64
	timestamp u64
	kind      string
	title     string
	body      string
	urgency   string
}

pub fn emit_daemon_event(state_dir string, kind string, title string, body string, urgency string) {
	os.mkdir_all(state_dir) or {}
	path := os.join_path(state_dir, 'events.jsonl')
	mut lines := (os.read_file(path) or { '' }).split_into_lines().filter(it.trim_space().len > 0)
	now_ms := u64(time.now().unix_milli())
	mut last_id := u64(0)
	if lines.len > 0 {
		if ev := json2.decode[DaemonEvent](lines.last()) {
			last_id = ev.id
		}
	}
	lines << json2.encode(DaemonEvent{
		id:        if now_ms > last_id + 1 { now_ms } else { last_id + 1 }
		timestamp: unix_now()
		kind:      kind
		title:     title
		body:      body
		urgency:   urgency
	})
	if lines.len > 40 {
		lines = lines[lines.len - 40..].clone()
	}
	tmp := '${path}.tmp'
	os.write_file(tmp, lines.join('\n') + '\n') or { return }
	os.mv(tmp, path) or {}
}
