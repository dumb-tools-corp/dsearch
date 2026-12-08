//! Tauri shell around the `dsearch` engine.
//!
//! Every command here is a thin adapter over `dsearch::api::Engine`, which keeps
//! the frontend decoupled from the indexing internals.

use dsearch::api::{Engine, PreviewPayload};
use dsearch::application::query_service::UnifiedSearchHit;
use serde_json::{json, Value};
use std::fs::OpenOptions;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::time::Duration;
use tauri::State;

struct AppState {
    /// `Err` holds the configuration error so the UI can display it instead of
    /// failing to start.
    engine: Mutex<Result<Engine, String>>,
}

fn with_engine<T>(
    state: &State<'_, AppState>,
    f: impl FnOnce(&Engine) -> Result<T, String>,
) -> Result<T, String> {
    let guard = state
        .engine
        .lock()
        .map_err(|_| "engine lock poisoned".to_string())?;
    match guard.as_ref() {
        Ok(engine) => f(engine),
        Err(error) => Err(error.clone()),
    }
}

fn with_engine_mut<T>(
    state: &State<'_, AppState>,
    f: impl FnOnce(&mut Engine) -> Result<T, String>,
) -> Result<T, String> {
    let mut guard = state
        .engine
        .lock()
        .map_err(|_| "engine lock poisoned".to_string())?;
    match guard.as_mut() {
        Ok(engine) => f(engine),
        Err(error) => Err(error.clone()),
    }
}

fn configure_detached(cmd: &mut Command) {
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        cmd.process_group(0);
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const DETACHED_PROCESS: u32 = 0x0000_0008;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(DETACHED_PROCESS | CREATE_NO_WINDOW);
    }
}

fn read_log_tail(path: &std::path::Path, max_chars: usize) -> String {
    let Ok(text) = std::fs::read_to_string(path) else {
        return String::new();
    };
    let skip = text.chars().count().saturating_sub(max_chars);
    text.chars().skip(skip).collect()
}

#[tauri::command]
fn search(
    state: State<'_, AppState>,
    query: String,
    limit: Option<usize>,
    semantic: Option<bool>,
) -> Result<Vec<UnifiedSearchHit>, String> {
    with_engine(&state, |engine| {
        engine
            .search(&query, limit.unwrap_or(20), semantic.unwrap_or(false))
            .map_err(|e| e.to_string())
    })
}

#[tauri::command]
fn preview(
    state: State<'_, AppState>,
    path: String,
    preview_path: Option<String>,
) -> Result<PreviewPayload, String> {
    with_engine(&state, |engine| {
        Ok(engine.preview(Path::new(&path), preview_path.as_deref().map(Path::new)))
    })
}

#[tauri::command]
fn status(state: State<'_, AppState>) -> Result<Value, String> {
    with_engine(&state, |engine| engine.status().map_err(|e| e.to_string()))
}

#[tauri::command]
fn db_path(state: State<'_, AppState>) -> Result<String, String> {
    with_engine(&state, |engine| {
        Ok(engine.db_path().to_string_lossy().into_owned())
    })
}

#[tauri::command]
fn get_settings(state: State<'_, AppState>) -> Result<Value, String> {
    with_engine(&state, |engine| Ok(engine.settings_json()))
}

#[tauri::command]
fn update_setting(state: State<'_, AppState>, key: String, value: String) -> Result<Value, String> {
    with_engine_mut(&state, |engine| {
        engine.set_setting(&key, &value).map_err(|e| e.to_string())
    })
}

#[tauri::command]
fn indexer_state(state: State<'_, AppState>) -> Result<Value, String> {
    with_engine(&state, |engine| {
        Ok(json!({
            "running": engine.indexer_running(),
            "pid": engine.indexer_pid(),
            "log_path": engine.state_dir().join("indexer.log"),
        }))
    })
}

#[tauri::command]
fn start_indexer(state: State<'_, AppState>) -> Result<Value, String> {
    let (running, config_path, state_dir) = with_engine(&state, |engine| {
        Ok((
            engine.indexer_running(),
            engine.config_path().to_path_buf(),
            engine.state_dir().to_path_buf(),
        ))
    })?;
    if running {
        return Ok(json!({ "status": "already-running" }));
    }

    std::fs::create_dir_all(&state_dir)
        .map_err(|e| format!("cannot create {}: {e}", state_dir.display()))?;
    let log_path = state_dir.join("indexer.log");
    let log = OpenOptions::new()
        .create(true)
        .append(true)
        .open(&log_path)
        .map_err(|e| format!("cannot open {}: {e}", log_path.display()))?;
    let exe = std::env::current_exe().map_err(|e| format!("cannot locate executable: {e}"))?;

    let mut cmd = Command::new(exe);
    cmd.arg("indexer")
        .env("DSEARCH_CONFIG", &config_path)
        .stdin(Stdio::null())
        .stdout(Stdio::from(log.try_clone().map_err(|e| e.to_string())?))
        .stderr(Stdio::from(log));
    configure_detached(&mut cmd);

    let mut child = cmd
        .spawn()
        .map_err(|e| format!("cannot start indexer: {e}"))?;
    let pid = child.id() as i32;

    // Give the child a moment so dependency/config errors surface synchronously.
    std::thread::sleep(Duration::from_millis(700));
    match child.try_wait() {
        Ok(Some(status)) => {
            let tail = read_log_tail(&log_path, 2000);
            Err(format!(
                "indexer exited immediately ({status}).\n{}",
                tail.trim()
            ))
        }
        _ => Ok(json!({
            "status": "started",
            "pid": pid,
            "log_path": log_path,
        })),
    }
}

#[tauri::command]
fn stop_indexer(state: State<'_, AppState>) -> Result<Value, String> {
    let pid = with_engine(&state, |engine| Ok(engine.indexer_pid()))?;
    let Some(pid) = pid else {
        return Ok(json!({ "status": "not-running" }));
    };

    let signal_sent = dsearch::platform::terminate_process(pid);
    for _ in 0..30 {
        std::thread::sleep(Duration::from_millis(100));
        let running = with_engine(&state, |engine| Ok(engine.indexer_running()))?;
        if !running {
            break;
        }
    }
    let running = with_engine(&state, |engine| Ok(engine.indexer_running()))?;
    if !running {
        with_engine(&state, |engine| {
            let _ = std::fs::remove_file(engine.daemon_pid_path());
            Ok(())
        })?;
    }

    Ok(json!({
        "status": if running { "stopping" } else { "stopped" },
        "pid": pid,
        "signal_sent": signal_sent,
    }))
}

/// Open a result with the platform default handler.
#[tauri::command]
fn open_path(path: String) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    let mut command = {
        let mut cmd = Command::new("explorer");
        cmd.arg(&path);
        cmd
    };
    #[cfg(target_os = "macos")]
    let mut command = {
        let mut cmd = Command::new("open");
        cmd.arg(&path);
        cmd
    };
    #[cfg(all(unix, not(target_os = "macos")))]
    let mut command = {
        let mut cmd = Command::new("xdg-open");
        cmd.arg(&path);
        cmd
    };

    command
        .spawn()
        .map(|_| ())
        .map_err(|e| format!("cannot open {path}: {e}"))
}

/// Run the background indexer in this process. Used by the `indexer` subcommand
/// so the desktop app owns the indexer without needing a separately installed
/// `dsearch` binary.
pub fn run_indexer() -> ! {
    use dsearch::cli::daemon_cmd::DaemonArgs;
    use dsearch::cli::{self, Cli, Commands};
    use dsearch::config::AppConfig;

    let cfg = match AppConfig::load() {
        Ok(cfg) => cfg,
        Err(error) => {
            eprintln!("{error}");
            std::process::exit(2);
        }
    };
    let cli = Cli {
        command: Commands::Daemon(DaemonArgs { no_images: false }),
    };
    match cli::dispatch(cli, &cfg) {
        Ok(()) => std::process::exit(0),
        Err(error) => {
            eprintln!("{error}");
            std::process::exit(1);
        }
    }
}

pub fn run() {
    let engine = Engine::load();
    let state = AppState {
        engine: Mutex::new(engine),
    };

    tauri::Builder::default()
        .manage(state)
        .invoke_handler(tauri::generate_handler![
            search,
            preview,
            status,
            db_path,
            get_settings,
            update_setting,
            indexer_state,
            start_indexer,
            stop_indexer,
            open_path
        ])
        .run(tauri::generate_context!())
        .expect("error while running dsearch UI");
}
