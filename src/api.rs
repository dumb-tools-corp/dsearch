//! Stable, serializable API for desktop frontends (Tauri).
//!
//! Frontends should depend on this module rather than on `adapters` or `cli`
//! internals. Everything returned here is already `serde`-friendly, so a Tauri
//! command can hand the values straight to JavaScript.

use crate::application::query_service::{unified_search, UnifiedSearchHit};
use crate::config::AppConfig;
use crate::error::Result;
use serde_json::Value;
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
        let dir = std::env::temp_dir().join(format!(
            "dsearch-api-{tag}-{}-{nonce}",
            std::process::id()
        ));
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
    fn status_reports_expected_keys() {
        let root = temp_dir("status");
        let config_path = root.join("config.toml");
        fs::write(
            &config_path,
            format!("[paths]\nstate_dir = \"{}\"\n", toml_path(&root.join("state"))),
        )
        .unwrap();

        let engine = Engine::load_from(config_path).unwrap();
        let status = engine.status().unwrap();
        assert!(status.is_object());
        let _ = fs::remove_dir_all(root);
    }
}
