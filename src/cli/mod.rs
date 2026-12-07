pub mod config_cmd;
pub mod daemon_cmd;
pub mod doctor_cmd;
pub mod index_cmd;
pub mod ocr_cmd;
pub mod query_cmd;
pub mod search_cmd;
pub mod status_cmd;

use crate::config::AppConfig;
use crate::error::Result;
use clap::{Parser, Subcommand};

#[derive(Parser, Debug)]
#[command(
    name = "dsearch",
    version,
    about = "Local-first file, document, handwritten-note, OCR, and multimodal search engine"
)]
pub struct Cli {
    #[command(subcommand)]
    pub command: Commands,
}

#[derive(Subcommand, Debug)]
pub enum Commands {
    /// Human-friendly search with clean terminal formatting (alias: `find`)
    #[command(visible_alias = "find")]
    Search(search_cmd::SearchArgs),
    /// Machine-readable JSON search for scripts and launchers
    Query(query_cmd::QueryArgs),
    /// Manage the sparse TF-IDF + FTS5 + OCR + embedding index
    Index(index_cmd::IndexArgs),
    /// Run real-time Linux inotify file watcher & incremental indexer
    Daemon(daemon_cmd::DaemonArgs),
    /// OCR a clipboard image or file (supports `--math` LaTeX)
    Ocr(ocr_cmd::OcrArgs),
    /// Show daemon health, active OCR/embedding queues, and pause state
    Status(status_cmd::StatusArgs),
    /// Diagnose local dependencies, models, inotify watches, and index health
    Doctor(doctor_cmd::DoctorArgs),
    /// Inspect and initialise dsearch configuration
    Config(config_cmd::ConfigArgs),
}

pub fn dispatch(cli: Cli, cfg: &AppConfig) -> Result<()> {
    // Allow diagnostic and configuration commands even when external tools are
    // missing so the user can inspect or disable them.
    if !matches!(cli.command, Commands::Config(_) | Commands::Doctor(_)) {
        cfg.ensure_required_dependencies()?;
    }
    match cli.command {
        Commands::Search(args) => search_cmd::run(args, cfg),
        Commands::Query(args) => query_cmd::run(args, cfg),
        Commands::Index(args) => index_cmd::run(args, cfg),
        Commands::Daemon(args) => daemon_cmd::run(args, cfg),
        Commands::Ocr(args) => ocr_cmd::run(args, cfg),
        Commands::Status(args) => status_cmd::run(args, cfg),
        Commands::Doctor(args) => doctor_cmd::run(args, cfg),
        Commands::Config(args) => config_cmd::run(args, cfg),
    }
}
