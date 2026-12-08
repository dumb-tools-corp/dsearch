//! Tauri shell around the `dsearch` engine.
//!
//! Every command here is a thin adapter over `dsearch::api::Engine`, which keeps
//! the frontend decoupled from the indexing internals.

use dsearch::api::Engine;
use dsearch::application::query_service::UnifiedSearchHit;
use serde_json::Value;
use std::process::Command;
use std::sync::Mutex;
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

pub fn run() {
    let engine = Engine::load();
    let state = AppState {
        engine: Mutex::new(engine),
    };

    tauri::Builder::default()
        .manage(state)
        .invoke_handler(tauri::generate_handler![
            search,
            status,
            db_path,
            get_settings,
            update_setting,
            open_path
        ])
        .run(tauri::generate_context!())
        .expect("error while running dsearch UI");
}
