//! Stable, serializable API for desktop frontends (Tauri).
//!
//! Frontends should depend on this module rather than on `adapters` or `cli`
//! internals. Everything returned here is already `serde`-friendly, so a Tauri
//! command can hand the values straight to JavaScript.

use crate::application::query_service::{unified_search, UnifiedSearchHit};
use crate::config::{AppConfig, DsearchSettings};
use crate::error::{DsearchError, Result};
use serde::Serialize;
use serde_json::{json, Value};
use std::io::Read;
use std::path::{Path, PathBuf};

const PREVIEW_TEXT_CHARS: usize = 20_000;
const PREVIEW_TEXT_BYTES: u64 = 2 * 1024 * 1024;
const PREVIEW_IMAGE_BYTES: u64 = 12 * 1024 * 1024;

/// A loaded engine bound to one configuration file and its SQLite index.
pub struct Engine {
    cfg: AppConfig,
}

/// Everything the UI needs to render a preview of one search hit.
#[derive(Debug, Clone, Serialize)]
pub struct PreviewPayload {
    /// `"text"`, `"image"`, or `"none"`.
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub data_url: Option<String>,
}

impl PreviewPayload {
    fn none() -> Self {
        Self {
            kind: "none".into(),
            text: None,
            data_url: None,
        }
    }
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

    /// Render a preview for a search hit. `preview_path` is the engine-generated
    /// thumbnail (PDF page or handwritten note page) when present.
    pub fn preview(&self, path: &Path, preview_path: Option<&Path>) -> PreviewPayload {
        if let Some(preview) = preview_path.filter(|p| !p.as_os_str().is_empty()) {
            if let Some(data_url) = image_data_url(preview) {
                return PreviewPayload {
                    kind: "image".into(),
                    text: None,
                    data_url: Some(data_url),
                };
            }
        }
        if is_image_path(path) {
            if let Some(data_url) = image_data_url(path) {
                return PreviewPayload {
                    kind: "image".into(),
                    text: None,
                    data_url: Some(data_url),
                };
            }
        }
        if let Some(text) = text_file_preview(path) {
            return PreviewPayload {
                kind: "text".into(),
                text: Some(text),
                data_url: None,
            };
        }
        PreviewPayload::none()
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

fn is_image_path(path: &Path) -> bool {
    matches!(
        path.extension()
            .and_then(|ext| ext.to_str())
            .map(|ext| ext.to_ascii_lowercase())
            .as_deref(),
        Some("png" | "jpg" | "jpeg" | "gif" | "webp" | "bmp" | "svg" | "avif")
    )
}

fn image_mime(path: &Path) -> &'static str {
    match path
        .extension()
        .and_then(|ext| ext.to_str())
        .map(|ext| ext.to_ascii_lowercase())
        .as_deref()
    {
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("gif") => "image/gif",
        Some("webp") => "image/webp",
        Some("bmp") => "image/bmp",
        Some("svg") => "image/svg+xml",
        Some("avif") => "image/avif",
        _ => "image/png",
    }
}

fn image_data_url(path: &Path) -> Option<String> {
    let meta = std::fs::metadata(path).ok()?;
    if !meta.is_file() || meta.len() > PREVIEW_IMAGE_BYTES {
        return None;
    }
    let bytes = std::fs::read(path).ok()?;
    use base64::Engine as _;
    let encoded = base64::engine::general_purpose::STANDARD.encode(bytes);
    Some(format!("data:{};base64,{}", image_mime(path), encoded))
}

fn is_text_path(path: &Path) -> bool {
    matches!(
        path.extension()
            .and_then(|ext| ext.to_str())
            .map(|ext| ext.to_ascii_lowercase())
            .as_deref(),
        Some(
            "txt"
                | "md"
                | "markdown"
                | "rst"
                | "org"
                | "tex"
                | "typ"
                | "py"
                | "c"
                | "cpp"
                | "cc"
                | "h"
                | "hpp"
                | "go"
                | "rs"
                | "ts"
                | "tsx"
                | "js"
                | "jsx"
                | "v"
                | "odin"
                | "java"
                | "kt"
                | "sh"
                | "fish"
                | "zsh"
                | "bash"
                | "qml"
                | "json"
                | "toml"
                | "yaml"
                | "yml"
                | "csv"
                | "tsv"
                | "html"
                | "htm"
                | "xml"
                | "css"
                | "scss"
                | "sql"
                | "ini"
                | "conf"
                | "cfg"
                | "log"
        )
    )
}

fn text_file_preview(path: &Path) -> Option<String> {
    if !is_text_path(path) {
        return None;
    }
    let meta = std::fs::metadata(path).ok()?;
    if !meta.is_file() {
        return None;
    }
    let file = std::fs::File::open(path).ok()?;
    let mut bytes = Vec::new();
    file.take(PREVIEW_TEXT_BYTES).read_to_end(&mut bytes).ok()?;
    let text = String::from_utf8_lossy(&bytes);
    let total = text.chars().count();
    let mut out: String = text.chars().take(PREVIEW_TEXT_CHARS).collect();
    if total > PREVIEW_TEXT_CHARS {
        out.push('…');
    }
    Some(out)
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
    fn preview_returns_text_for_markdown() {
        let root = temp_dir("preview-text");
        let file = root.join("note.md");
        fs::write(&file, "# Entropy\nHeat flows from hot to cold.").unwrap();

        let path = root.join("config.toml");
        fs::write(
            &path,
            format!(
                "[paths]\nstate_dir = \"{}\"\n",
                toml_path(&root.join("state"))
            ),
        )
        .unwrap();
        let engine = Engine::load_from(path).unwrap();

        let preview = engine.preview(&file, None);
        assert_eq!(preview.kind, "text");
        assert!(preview.text.unwrap().contains("Entropy"));
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn preview_returns_image_data_url() {
        let root = temp_dir("preview-image");
        let file = root.join("pixel.png");
        fs::write(&file, [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).unwrap();

        let path = root.join("config.toml");
        fs::write(
            &path,
            format!(
                "[paths]\nstate_dir = \"{}\"\n",
                toml_path(&root.join("state"))
            ),
        )
        .unwrap();
        let engine = Engine::load_from(path).unwrap();

        let preview = engine.preview(&file, None);
        assert_eq!(preview.kind, "image");
        assert!(preview
            .data_url
            .unwrap()
            .starts_with("data:image/png;base64,"));
        let _ = fs::remove_dir_all(root);
    }

    #[test]
    fn preview_returns_none_for_unknown_binary() {
        let root = temp_dir("preview-none");
        let file = root.join("archive.bin");
        fs::write(&file, [0x00, 0x01, 0x02, 0x03]).unwrap();

        let path = root.join("config.toml");
        fs::write(
            &path,
            format!(
                "[paths]\nstate_dir = \"{}\"\n",
                toml_path(&root.join("state"))
            ),
        )
        .unwrap();
        let engine = Engine::load_from(path).unwrap();

        assert_eq!(engine.preview(&file, None).kind, "none");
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
