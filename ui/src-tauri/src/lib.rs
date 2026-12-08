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
use tauri::{AppHandle, Manager, State};

/// Name of the HKCU `Run` value used for the "start at sign-in" toggle.
const AUTOSTART_VALUE: &str = "dsearch";
const AUTOSTART_KEY: &str = r"HKCU\Software\Microsoft\Windows\CurrentVersion\Run";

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

#[cfg(windows)]
fn run_reg(args: &[&str]) -> Result<std::process::Output, String> {
    Command::new("reg")
        .args(args)
        .output()
        .map_err(|e| format!("cannot run reg.exe: {e}"))
}

#[cfg(windows)]
fn autostart_enabled(value_name: &str) -> Result<bool, String> {
    let output = run_reg(&["query", AUTOSTART_KEY, "/v", value_name])?;
    Ok(output.status.success())
}

#[cfg(windows)]
fn apply_autostart(value_name: &str, enabled: bool) -> Result<(), String> {
    let output = if enabled {
        let exe = std::env::current_exe().map_err(|e| format!("cannot locate executable: {e}"))?;
        // Quote the path so sign-in launches work from directories with spaces,
        // and start hidden so sign-in does not steal focus (the tray icon and
        // global hotkey make the window reachable).
        let quoted = format!("\"{}\" --hidden", exe.display());
        run_reg(&[
            "add",
            AUTOSTART_KEY,
            "/v",
            value_name,
            "/t",
            "REG_SZ",
            "/d",
            &quoted,
            "/f",
        ])?
    } else {
        run_reg(&["delete", AUTOSTART_KEY, "/v", value_name, "/f"])?
    };
    if !output.status.success() && enabled {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!("reg.exe failed: {}", stderr.trim()));
    }
    Ok(())
}

/// Whether the HKCU `Run` entry is present.
#[tauri::command]
fn autostart_status() -> Result<Value, String> {
    #[cfg(windows)]
    {
        Ok(json!({
            "supported": true,
            "enabled": autostart_enabled(AUTOSTART_VALUE)?,
        }))
    }
    #[cfg(not(windows))]
    {
        Ok(json!({ "supported": false, "enabled": false }))
    }
}

/// Create or remove the HKCU `Run` entry. Uses the `Run` key instead of a
/// scheduled task so no administrator rights are required.
#[tauri::command]
fn set_autostart(enabled: bool) -> Result<Value, String> {
    #[cfg(windows)]
    {
        apply_autostart(AUTOSTART_VALUE, enabled)?;
        Ok(json!({ "supported": true, "enabled": enabled }))
    }
    #[cfg(not(windows))]
    {
        let _ = enabled;
        Err("autostart is only implemented on Windows".into())
    }
}

fn toggle_main_window(app: &AppHandle) {
    let Some(window) = app.get_webview_window("main") else {
        return;
    };
    // Toggle purely on visibility: the window may be visible but not focused
    // (e.g. another app is foreground), and the hotkey should still hide it.
    if window.is_visible().unwrap_or(false) {
        let _ = window.hide();
        return;
    }
    let _ = window.show();
    let _ = window.unminimize();
    let _ = window.set_focus();
}

/// Append a line to `<state_dir>/ui.log`. The GUI subsystem has no console, so
/// startup problems (tray, hotkey registration) would otherwise be invisible.
fn ui_log(app: &AppHandle, message: &str) {
    let Some(state) = app.try_state::<AppState>() else {
        return;
    };
    let Ok(guard) = state.engine.lock() else {
        return;
    };
    let Ok(engine) = guard.as_ref() else {
        return;
    };
    let state_dir = engine.state_dir();
    let _ = std::fs::create_dir_all(state_dir);
    if let Ok(mut file) = OpenOptions::new()
        .create(true)
        .append(true)
        .open(state_dir.join("ui.log"))
    {
        use std::io::Write as _;
        let _ = writeln!(file, "{message}");
    }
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

fn build_tray(app: &AppHandle) -> tauri::Result<()> {
    use tauri::menu::{Menu, MenuItem};
    use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};

    let show = MenuItem::with_id(app, "show", "Show / hide", true, None::<&str>)?;
    let quit = MenuItem::with_id(app, "quit", "Quit", true, None::<&str>)?;
    let menu = Menu::with_items(app, &[&show, &quit])?;

    let mut builder = TrayIconBuilder::with_id("dsearch")
        .tooltip("dsearch")
        .menu(&menu)
        .show_menu_on_left_click(false)
        .on_menu_event(|app, event| match event.id.as_ref() {
            "show" => toggle_main_window(app),
            "quit" => app.exit(0),
            _ => {}
        })
        .on_tray_icon_event(|tray, event| {
            if let TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                ..
            } = event
            {
                toggle_main_window(tray.app_handle());
            }
        });
    if let Some(icon) = app.default_window_icon() {
        builder = builder.icon(icon.clone());
    }
    builder.build(app)?;
    Ok(())
}

fn register_hotkey(app: &AppHandle) -> Result<(), String> {
    use tauri_plugin_global_shortcut::{
        Code, GlobalShortcutExt, Modifiers, Shortcut, ShortcutState,
    };

    let shortcut = Shortcut::new(Some(Modifiers::SUPER | Modifiers::SHIFT), Code::KeyD);
    app.global_shortcut()
        .on_shortcut(shortcut, |app, _shortcut, event| {
            if event.state() == ShortcutState::Pressed {
                ui_log(app, "hotkey: Win+Shift+D pressed");
                toggle_main_window(app);
            }
        })
        .map_err(|e| e.to_string())
}

pub fn run() {
    let engine = Engine::load();
    let state = AppState {
        engine: Mutex::new(engine),
    };
    let start_hidden = std::env::args().any(|arg| arg == "--hidden");

    let builder = tauri::Builder::default()
        .plugin(tauri_plugin_global_shortcut::Builder::new().build())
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
            autostart_status,
            set_autostart,
            open_path
        ])
        .setup(move |app| {
            let handle = app.handle().clone();
            match build_tray(&handle) {
                Ok(()) => ui_log(&handle, "tray: ready"),
                Err(error) => ui_log(&handle, &format!("tray unavailable: {error}")),
            }
            match register_hotkey(&handle) {
                Ok(()) => ui_log(&handle, "hotkey: registered Win+Shift+D"),
                Err(error) => ui_log(&handle, &format!("hotkey unavailable: {error}")),
            }
            if start_hidden {
                if let Some(window) = app.get_webview_window("main") {
                    let _ = window.hide();
                }
            }
            Ok(())
        });

    builder
        .run(tauri::generate_context!())
        .expect("error while running dsearch UI");
}

#[cfg(all(test, windows))]
mod tests {
    use super::{apply_autostart, autostart_enabled};

    #[test]
    fn autostart_registry_entry_round_trips() {
        // Use a throwaway value name so the test never touches the real entry.
        let value = format!("dsearch-test-{}", std::process::id());
        let _ = apply_autostart(&value, false);
        assert!(!autostart_enabled(&value).unwrap());

        apply_autostart(&value, true).unwrap();
        assert!(autostart_enabled(&value).unwrap());

        apply_autostart(&value, false).unwrap();
        assert!(!autostart_enabled(&value).unwrap());
    }
}
