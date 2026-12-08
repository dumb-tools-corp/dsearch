use crate::config::ResourceConfig;
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::Path;
use std::sync::{Condvar, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// Lazy, thread-safe holder for heavy ML models (embeddings, SmolVLM, OCR) that
/// automatically unloads from RAM once unused past `idle_timeout`.
pub struct IdleSlot<T> {
    idle_timeout: Duration,
    inner: Mutex<Option<LoadedModel<T>>>,
}

struct LoadedModel<T> {
    value: T,
    last_used: Instant,
}

impl<T> IdleSlot<T> {
    pub fn new(idle_timeout: Duration) -> Self {
        Self {
            idle_timeout,
            inner: Mutex::new(None),
        }
    }

    #[allow(dead_code)]
    pub fn idle_timeout(&self) -> Duration {
        self.idle_timeout
    }

    /// Borrow the loaded model mutably, initialising it lazily on first use and
    /// refreshing its last-used timestamp.
    pub fn with_mut<R, E, Init, Use>(&self, init: Init, use_fn: Use) -> std::result::Result<R, E>
    where
        Init: FnOnce() -> std::result::Result<T, E>,
        Use: FnOnce(&mut T) -> std::result::Result<R, E>,
    {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        if guard.is_none() {
            let value = init()?;
            *guard = Some(LoadedModel {
                value,
                last_used: Instant::now(),
            });
        }
        let slot = guard.as_mut().expect("model just initialised");
        slot.last_used = Instant::now();
        let result = use_fn(&mut slot.value);
        slot.last_used = Instant::now();
        result
    }

    /// Unload the model if it has been idle for at least `idle_timeout`.
    /// Returns `true` if a loaded model was dropped.
    pub fn unload_if_idle(&self, now: Instant) -> bool {
        if self.idle_timeout.is_zero() {
            return false;
        }
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        let expired = guard
            .as_ref()
            .map(|loaded| now.saturating_duration_since(loaded.last_used) >= self.idle_timeout)
            .unwrap_or(false);
        if expired {
            *guard = None;
            return true;
        }
        false
    }

    /// Drop any loaded model immediately regardless of timeout.
    #[allow(dead_code)]
    pub fn force_unload(&self) -> bool {
        let mut guard = self.inner.lock().unwrap_or_else(|e| e.into_inner());
        guard.take().is_some()
    }

    #[allow(dead_code)]
    pub fn is_loaded(&self) -> bool {
        self.inner
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .is_some()
    }
}

/// Bounded concurrency throttle for OCR and embedding worker queues.
pub struct WorkerThrottle {
    max_workers: usize,
    active: Mutex<usize>,
    available: Condvar,
}

pub struct WorkerPermit<'a> {
    throttle: &'a WorkerThrottle,
}

impl Drop for WorkerPermit<'_> {
    fn drop(&mut self) {
        let mut active = self
            .throttle
            .active
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        *active = active.saturating_sub(1);
        self.throttle.available.notify_one();
    }
}

impl WorkerThrottle {
    pub fn new(max_workers: usize) -> Self {
        Self {
            max_workers: max_workers.max(1),
            active: Mutex::new(0),
            available: Condvar::new(),
        }
    }

    #[allow(dead_code)]
    pub fn max_workers(&self) -> usize {
        self.max_workers
    }

    pub fn active_count(&self) -> usize {
        *self.active.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn acquire(&self) -> WorkerPermit<'_> {
        let mut active = self.active.lock().unwrap_or_else(|e| e.into_inner());
        while *active >= self.max_workers {
            active = self
                .available
                .wait(active)
                .unwrap_or_else(|e| e.into_inner());
        }
        *active += 1;
        WorkerPermit { throttle: self }
    }
}

/// Lower CPU scheduling priority (`nice`) and optionally put the current process
/// into the Linux `IDLE` IO scheduling class (`ionice -c 3`). Failures are
/// ignored because unprivileged containers or kernels may restrict `ioprio_set`.
pub fn apply_background_priority(nice_level: i32, ionice_idle: bool) {
    crate::platform::lower_priority(nice_level, ionice_idle);
}

/// Returns `true` when the machine is running on battery power.
#[cfg(target_os = "linux")]
pub fn is_on_battery() -> bool {
    is_on_battery_in(Path::new("/sys/class/power_supply"))
}

#[cfg(windows)]
pub fn is_on_battery() -> bool {
    use windows_sys::Win32::System::Power::{GetSystemPowerStatus, SYSTEM_POWER_STATUS};

    // `ACLineStatus`: 0 = offline (battery), 1 = online, 255 = unknown.
    let mut status: SYSTEM_POWER_STATUS = unsafe { std::mem::zeroed() };
    if unsafe { GetSystemPowerStatus(&mut status) } == 0 {
        return false;
    }
    status.ACLineStatus == 0
}

#[cfg(not(any(target_os = "linux", windows)))]
pub fn is_on_battery() -> bool {
    false
}

#[cfg_attr(windows, allow(dead_code))]
fn is_on_battery_in(base: &Path) -> bool {
    let Ok(entries) = fs::read_dir(base) else {
        return false;
    };
    let mut saw_mains_online = false;
    let mut saw_discharging_battery = false;
    for entry in entries.flatten() {
        let path = entry.path();
        let kind = fs::read_to_string(path.join("type"))
            .unwrap_or_default()
            .trim()
            .to_ascii_lowercase();
        if kind == "mains" || kind == "usb" {
            let online = fs::read_to_string(path.join("online"))
                .unwrap_or_default()
                .trim()
                .to_string();
            if online == "1" {
                saw_mains_online = true;
            }
        } else if kind == "battery" {
            let status = fs::read_to_string(path.join("status"))
                .unwrap_or_default()
                .trim()
                .to_ascii_lowercase();
            if status == "discharging" {
                saw_discharging_battery = true;
            }
        }
    }
    !saw_mains_online && saw_discharging_battery
}

/// 1-minute system load average divided by logical CPU cores (Linux).
#[cfg(target_os = "linux")]
pub fn current_load_per_core() -> Option<f64> {
    let raw = fs::read_to_string("/proc/loadavg").ok()?;
    let load_1m = raw.split_whitespace().next()?.parse::<f64>().ok()?;
    let cores = std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(1)
        .max(1) as f64;
    Some((load_1m / cores * 100.0).round() / 100.0)
}

/// Overall CPU utilisation in the last sampling window (Windows). `GetSystemTimes`
/// only reports cumulative counters, so the value is derived from the delta
/// between two calls. Calls closer together than the sampling window reuse the
/// previous result to keep per-file indexing loops cheap.
#[cfg(windows)]
pub fn current_load_per_core() -> Option<f64> {
    use std::sync::{Mutex, OnceLock};
    use std::time::Instant;
    use windows_sys::Win32::Foundation::FILETIME;
    use windows_sys::Win32::System::Threading::GetSystemTimes;

    const SAMPLE_WINDOW: Duration = Duration::from_millis(250);

    struct Sample {
        at: Instant,
        idle: u64,
        total: u64,
    }

    static LAST: OnceLock<Mutex<Option<(Sample, Option<f64>)>>> = OnceLock::new();

    fn counter_to_u64(ft: FILETIME) -> u64 {
        ((ft.dwHighDateTime as u64) << 32) | ft.dwLowDateTime as u64
    }

    let mut idle = FILETIME {
        dwLowDateTime: 0,
        dwHighDateTime: 0,
    };
    let mut kernel = idle;
    let mut user = idle;
    if unsafe { GetSystemTimes(&mut idle, &mut kernel, &mut user) } == 0 {
        return None;
    }
    let sample = Sample {
        at: Instant::now(),
        idle: counter_to_u64(idle),
        // Kernel time already includes idle time.
        total: counter_to_u64(kernel) + counter_to_u64(user),
    };

    let state = LAST.get_or_init(|| Mutex::new(None));
    let mut guard = state.lock().unwrap_or_else(|e| e.into_inner());
    let Some((previous, cached)) = guard.as_ref() else {
        *guard = Some((sample, None));
        return None;
    };
    if sample.at.saturating_duration_since(previous.at) < SAMPLE_WINDOW {
        return *cached;
    }

    let idle_delta = sample.idle.saturating_sub(previous.idle) as f64;
    let total_delta = sample.total.saturating_sub(previous.total) as f64;
    let load = if total_delta > 0.0 {
        Some(((total_delta - idle_delta) / total_delta).clamp(0.0, 1.0))
    } else {
        *cached
    };
    *guard = Some((sample, load));
    load
}

#[cfg(not(any(target_os = "linux", windows)))]
pub fn current_load_per_core() -> Option<f64> {
    None
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ResourceGuardStatus {
    pub paused: bool,
    pub reason: Option<String>,
    pub on_battery: bool,
    pub load_per_core: Option<f64>,
}

pub fn evaluate_heavy_ml_pause(cfg: &ResourceConfig, state_dir: &Path) -> ResourceGuardStatus {
    let on_battery = is_on_battery();
    let load_per_core = current_load_per_core();
    let manual_pause = state_dir.join("ml.paused").exists();
    evaluate_pause_inputs(cfg, manual_pause, on_battery, load_per_core)
}

fn evaluate_pause_inputs(
    cfg: &ResourceConfig,
    manual_pause: bool,
    on_battery: bool,
    load_per_core: Option<f64>,
) -> ResourceGuardStatus {
    if manual_pause {
        return ResourceGuardStatus {
            paused: true,
            reason: Some("manual_pause".into()),
            on_battery,
            load_per_core,
        };
    }
    if cfg.pause_on_battery && on_battery {
        return ResourceGuardStatus {
            paused: true,
            reason: Some("battery".into()),
            on_battery,
            load_per_core,
        };
    }
    if cfg.max_cpu_load_per_core > 0.0 {
        if let Some(load) = load_per_core {
            if load > cfg.max_cpu_load_per_core {
                return ResourceGuardStatus {
                    paused: true,
                    reason: Some(format!(
                        "high_cpu_load ({load:.2} > {:.2})",
                        cfg.max_cpu_load_per_core
                    )),
                    on_battery,
                    load_per_core,
                };
            }
        }
    }
    ResourceGuardStatus {
        paused: false,
        reason: None,
        on_battery,
        load_per_core,
    }
}

pub fn is_pid_alive(pid: i32) -> bool {
    crate::platform::process_alive(pid)
}

pub fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonRuntimeState {
    pub pid: u32,
    pub started_at: u64,
    pub last_heartbeat: u64,
    pub paused: bool,
    pub pause_reason: Option<String>,
    pub active_workers: usize,
    pub max_workers: usize,
    pub model_idle_timeout_seconds: u64,
    pub models_unloaded_total: u64,
}

pub fn write_daemon_state(path: &Path, state: &DaemonRuntimeState) {
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let tmp = path.with_extension("json.tmp");
    if let Ok(payload) = serde_json::to_string_pretty(state) {
        if fs::write(&tmp, payload).is_ok() {
            let _ = fs::rename(&tmp, path);
        }
    }
}

pub fn read_daemon_state(path: &Path) -> Option<DaemonRuntimeState> {
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str(&raw).ok()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DaemonEvent {
    pub id: u64,
    pub timestamp: u64,
    pub kind: String,
    pub title: String,
    pub body: String,
    pub urgency: String,
}

/// Append a lightweight daemon/indexer notification event to
/// `<state_dir>/events.jsonl` (capped to the latest 40 lines) so desktop shells
/// like Quickshell can watch it with zero polling overhead.
pub fn emit_daemon_event(state_dir: &Path, kind: &str, title: &str, body: &str, urgency: &str) {
    let _ = fs::create_dir_all(state_dir);
    let path = state_dir.join("events.jsonl");
    let mut lines: Vec<String> = fs::read_to_string(&path)
        .unwrap_or_default()
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(str::to_string)
        .collect();
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64;
    let last_id = lines
        .last()
        .and_then(|l| serde_json::from_str::<DaemonEvent>(l).ok())
        .map(|e| e.id)
        .unwrap_or(0);
    let event = DaemonEvent {
        id: now_ms.max(last_id + 1),
        timestamp: unix_now(),
        kind: kind.to_string(),
        title: title.to_string(),
        body: body.to_string(),
        urgency: urgency.to_string(),
    };
    if let Ok(line) = serde_json::to_string(&event) {
        lines.push(line);
        if lines.len() > 40 {
            let excess = lines.len() - 40;
            lines.drain(0..excess);
        }
        let tmp = path.with_extension("jsonl.tmp");
        if fs::write(&tmp, lines.join("\n") + "\n").is_ok() {
            let _ = fs::rename(&tmp, &path);
        }
    }
}

#[allow(dead_code)]
pub fn read_daemon_events(state_dir: &Path, since_id: u64) -> Vec<DaemonEvent> {
    let path = state_dir.join("events.jsonl");
    let Ok(raw) = fs::read_to_string(path) else {
        return Vec::new();
    };
    raw.lines()
        .filter_map(|line| serde_json::from_str::<DaemonEvent>(line).ok())
        .filter(|ev| ev.id > since_id)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;

    #[test]
    fn idle_slot_unloads_after_timeout_and_reloads_on_next_use() {
        let slot = IdleSlot::new(Duration::from_millis(50));
        assert!(!slot.is_loaded());

        let init_calls = AtomicUsize::new(0);
        let v: usize = slot
            .with_mut(
                || {
                    init_calls.fetch_add(1, Ordering::SeqCst);
                    Ok::<usize, String>(42)
                },
                |val| Ok(*val),
            )
            .unwrap();
        assert_eq!(v, 42);
        assert!(slot.is_loaded());
        assert_eq!(init_calls.load(Ordering::SeqCst), 1);

        assert!(!slot.unload_if_idle(Instant::now()));
        assert!(slot.is_loaded());

        let future = Instant::now() + Duration::from_millis(120);
        assert!(slot.unload_if_idle(future));
        assert!(!slot.is_loaded());

        let v2: usize = slot
            .with_mut(
                || {
                    init_calls.fetch_add(1, Ordering::SeqCst);
                    Ok::<usize, String>(99)
                },
                |val| Ok(*val),
            )
            .unwrap();
        assert_eq!(v2, 99);
        assert_eq!(init_calls.load(Ordering::SeqCst), 2);
    }

    #[test]
    fn idle_slot_with_zero_timeout_never_evicts() {
        let slot = IdleSlot::new(Duration::ZERO);
        let _: usize = slot
            .with_mut(|| Ok::<usize, String>(7), |val| Ok(*val))
            .unwrap();
        assert!(!slot.unload_if_idle(Instant::now() + Duration::from_secs(9999)));
        assert!(slot.is_loaded());
    }

    #[test]
    fn worker_throttle_caps_concurrent_permits() {
        let throttle = Arc::new(WorkerThrottle::new(2));
        let p1 = throttle.acquire();
        let p2 = throttle.acquire();
        assert_eq!(throttle.active_count(), 2);
        drop(p1);
        assert_eq!(throttle.active_count(), 1);
        drop(p2);
        assert_eq!(throttle.active_count(), 0);
    }

    #[test]
    fn pause_guard_triggers_on_battery_high_load_and_manual_flag() {
        let cfg = ResourceConfig {
            pause_on_battery: true,
            max_cpu_load_per_core: 0.8,
            ..ResourceConfig::default()
        };
        let battery = evaluate_pause_inputs(&cfg, false, true, Some(0.2));
        assert!(battery.paused);
        assert_eq!(battery.reason.as_deref(), Some("battery"));

        let cpu = evaluate_pause_inputs(&cfg, false, false, Some(1.2));
        assert!(cpu.paused);
        assert!(cpu.reason.unwrap().starts_with("high_cpu_load"));

        let manual = evaluate_pause_inputs(&cfg, true, false, Some(0.1));
        assert!(manual.paused);
        assert_eq!(manual.reason.as_deref(), Some("manual_pause"));

        let clear = evaluate_pause_inputs(&cfg, false, false, Some(0.4));
        assert!(!clear.paused);
        assert!(clear.reason.is_none());
    }

    #[test]
    fn sysfs_battery_detection_handles_ac_and_discharging() {
        let root = std::env::temp_dir().join(format!(
            "dsearch-power-test-{}-{}",
            std::process::id(),
            unix_now()
        ));
        let bat = root.join("BAT0");
        let ac = root.join("AC");
        fs::create_dir_all(&bat).unwrap();
        fs::create_dir_all(&ac).unwrap();
        fs::write(bat.join("type"), "Battery\n").unwrap();
        fs::write(bat.join("status"), "Discharging\n").unwrap();
        fs::write(ac.join("type"), "Mains\n").unwrap();
        fs::write(ac.join("online"), "0\n").unwrap();
        assert!(is_on_battery_in(&root));

        fs::write(ac.join("online"), "1\n").unwrap();
        assert!(!is_on_battery_in(&root));
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn daemon_events_append_and_filter_by_cursor() {
        let root = std::env::temp_dir().join(format!(
            "dsearch-events-test-{}-{}",
            std::process::id(),
            unix_now()
        ));
        emit_daemon_event(&root, "browser_capture", "Captured", "Rust docs", "low");
        emit_daemon_event(&root, "ocr_complete", "OCR done", "Indexed 2 images", "low");
        let all = read_daemon_events(&root, 0);
        assert_eq!(all.len(), 2);
        assert_eq!(all[0].kind, "browser_capture");
        assert_eq!(all[1].kind, "ocr_complete");
        let after_first = read_daemon_events(&root, all[0].id);
        assert_eq!(after_first.len(), 1);
        assert_eq!(after_first[0].kind, "ocr_complete");
        let _ = fs::remove_dir_all(root);
    }
}
