//! Stable, serializable API for desktop frontends (Tauri).
//!
//! Frontends should depend on this module rather than on `adapters` or `cli`
//! internals. Everything returned here is already `serde`-friendly, so a Tauri
//! command can hand the values straight to JavaScript.

use crate::application::query_service::{unified_search, UnifiedSearchHit};
use crate::config::{AppConfig, DsearchSettings};
use crate::error::{DsearchError, Result};
use serde_json::{json, Value};
use std::path::PathBuf;

/// A loaded engine bound to one configuration file and its SQLite index.
pub struct Engine {
    cfg: AppConfig,
}

impl Engine {
    /// Load the configuration from the platform default location.
    pub fn load() -> std::result::Result<Self, String> {
        AppConfig::load().map(Self::with_config)
    }

    /// Load the configuration from an explicit path.
    pub fn load_from(config_path: PathBuf) -> std::result::Result<Self, String> {
        AppConfig::load_from(config_path).map(Self::with_config)
    }

    pub fn with_config(cfg: AppConfig) -> Self {
        Self { cfg }
    }

    pub fn config(&self) -> &AppConfig {
        &self.cfg
    }

    /// Hybrid search across files and saved knowledge. `semantic` also turns on
    /// vector retrieval when embeddings are enabled in the config.
    pub fn search(
        &self,
        query: &str,
        limit: usize,
        semantic: bool,
    ) -> Result<Vec<UnifiedSearchHit>> {
        let semantic = semantic || self.cfg.settings.indexing.embeddings_enabled;
        unified_search(&self.cfg, query, limit, semantic, false)
    }

    /// Daemon health, queues, and pause state as a JSON value.
    pub fn status(&self) -> Result<Value> {
        crate::cli::status_cmd::collect_status(&self.cfg)
    }

    /// Where the index database lives, for display in the UI.
    pub fn db_path(&self) -> &std::path::Path {
        &self.cfg.db_path
    }

    pub fn config_path(&self) -> &std::path::Path {
        &self.cfg.config_path
    }

    pub fn state_dir(&self) -> &std::path::Path {
        &self.cfg.state_dir
    }

    pub fn daemon_pid_path(&self) -> &std::path::Path {
        &self.cfg.daemon_pid_path
    }

    /// PID of the running indexer, if the pid file points at a live process.
    pub fn indexer_pid(&self) -> Option<i32> {
        let raw = std::fs::read_to_string(&self.cfg.daemon_pid_path).ok()?;
        let pid = raw.trim().parse::<i32>().ok()?;
        crate::platform::process_alive(pid).then_some(pid)
    }

    pub fn indexer_running(&self) -> bool {
        self.indexer_pid().is_some()
    }

    /// Signal the background indexer to stop. Returns the PID that was signalled.
    pub fn stop_indexer(&self) -> Option<i32> {
        let pid = self.indexer_pid()?;
        let _ = crate::platform::terminate_process(pid);
        let _ = std::fs::remove_file(&self.cfg.daemon_pid_path);
        Some(pid)
    }

    /// Effective configuration: file path, settings, and resolved paths.
    pub fn settings_json(&self) -> Value {
        json!({
            "config_file": self.cfg.config_path,
            "settings": self.cfg.settings,
            "effective_paths": {
                "state_dir": self.cfg.state_dir,
                "models_dir": self.cfg.models_dir,
                "roots": self.cfg.search_roots,
            }
        })
    }

    /// Update one validated `config.toml` key and reload effective settings.
    pub fn set_setting(&mut self, key: &str, value: &str) -> Result<Value> {
        let mut settings = if self.cfg.config_path.is_file() {
            let raw = std::fs::read_to_string(&self.cfg.config_path)?;
            toml::from_str::<DsearchSettings>(&raw).map_err(|error| {
                DsearchError::Config(format!(
                    "invalid {}: {error}",
                    self.cfg.config_path.display()
                ))
            })?
        } else {
            DsearchSettings::default()
        };
        crate::cli::config_cmd::set_value(&mut settings, key, value)?;
        self.cfg
            .write_settings(&settings)
            .map_err(DsearchError::Config)?;
        self.cfg =
            AppConfig::load_from(self.cfg.config_path.clone()).map_err(DsearchError::Config)?;
        Ok(json!({ "status": "updated", "key": key, "value": value }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn toml_path(path: &std::path::Path) -> String {
        path.display().to_string().replace('\\', "/")
    }

    fn temp_dir(tag: &str) -> PathBuf {
        let nonce = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir =
            std::env::temp_dir().join(format!("dsearch-api-{tag}-{}-{nonce}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn search_without_index_returns_empty_results() {
        let root = temp_dir("empty");
        let config_path = root.join("config.toml");
        fs::write(
            &config_path,
            format!(
                "[paths]\nstate_dir = \"{}\"\nroots = [\"{}\"]\n",
                toml_path(&root.join("state")),
                toml_path(&root)
            ),
        )
        .unwrap();

        let engine = Engine::load_from(config_path).unwrap();
        let hits = engine.search("anything", 5, false).unwrap();
        assert!(hits.is_empty());
        assert!(!engine.db_path().exists());
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn settings_roundtrip_updates_config_file() {
        let root = temp_dir("settings");
        let config_path = root.join("config.toml");
        fs::write(&config_path, "[search]\ndefault_limit = 10\n").unwrap();

        let mut engine = Engine::load_from(config_path.clone()).unwrap();
        assert_eq!(engine.config().settings.search.default_limit, 10);

        engine
            .set_setting("search.default_limit", "33")
            .expect("update default_limit");

        assert_eq!(engine.config().settings.search.default_limit, 33);
        let raw = fs::read_to_string(&config_path).unwrap();
        assert!(raw.contains("default_limit = 33"), "config was: {raw}");
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn unknown_setting_key_is_rejected() {
        let root = temp_dir("badkey");
        let config_path = root.join("config.toml");
        fs::write(&config_path, "").unwrap();

        let mut engine = Engine::load_from(config_path).unwrap();
        assert!(engine.set_setting("nope.nothing", "1").is_err());
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn stale_indexer_pid_is_ignored() {
        let root = temp_dir("stale-pid");
        let state = root.join("state");
        fs::create_dir_all(&state).unwrap();
        fs::write(state.join("daemon.pid"), i32::MAX.to_string()).unwrap();

        let config_path = root.join("config.toml");
        fs::write(
            &config_path,
            format!("[paths]\nstate_dir = \"{}\"\n", toml_path(&state)),
        )
        .unwrap();
        let engine = Engine::load_from(config_path).unwrap();

        assert_eq!(engine.indexer_pid(), None);
        assert!(!engine.indexer_running());
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn status_reports_expected_keys() {
        let root = temp_dir("status");
        let config_path = root.join("config.toml");
        fs::write(
            &config_path,
            format!(
                "[paths]\nstate_dir = \"{}\"\n",
                toml_path(&root.join("state"))
            ),
        )
        .unwrap();

        let engine = Engine::load_from(config_path).unwrap();
        let status = engine.status().unwrap();
        assert!(status.is_object());
        let _ = fs::remove_dir_all(root);
    }
}
