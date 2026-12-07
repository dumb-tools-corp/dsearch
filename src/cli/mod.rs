pub mod calendar_cmd;
pub mod config_cmd;
pub mod daemon_cmd;
pub mod doctor_cmd;
pub mod index_cmd;
pub mod ocr_cmd;
pub mod query_cmd;
pub mod search_cmd;
pub mod serve_cmd;
pub mod status_cmd;

use crate::config::AppConfig;
use crate::error::Result;
use clap::{Args, CommandFactory, Parser, Subcommand};
use clap_complete::Shell;

#[derive(Parser, Debug)]
#[command(
    name = "dsearch",
    version,
    about = "Local-first indexer, file watcher, OCR, RAG, and personal knowledge engine"
)]
pub struct Cli {
    #[command(subcommand)]
    pub command: Commands,
}

#[derive(Subcommand, Debug)]
pub enum Commands {
    /// Inspect and initialise dsearch configuration
    Config(config_cmd::ConfigArgs),
    /// Manage the sparse TF-IDF + FTS5 + image OCR/VLM index
    Index(index_cmd::IndexArgs),
    /// Unified filename + sparse vector + FTS5 + vision search
    Query(query_cmd::QueryArgs),
    /// Run real-time Linux inotify file watcher & incremental indexer
    Daemon(daemon_cmd::DaemonArgs),
    /// Extract Markdown with Pix2Text, TrOCR, or legacy RapidOCR
    Ocr(ocr_cmd::OcrArgs),
    /// Diagnose local dependencies, models, inotify watches, local API and worker state
    Doctor(doctor_cmd::DoctorArgs),
    /// List, create, or launch desktop calendar events
    Calendar(calendar_cmd::CalendarArgs),
    /// Run the headless local dsearch HTTP/SSE API service
    Serve,
    /// Search indexed files and local knowledge
    Search(search_cmd::SearchArgs),
    /// Show daemon health, active OCR/embedding queues, and pause state
    Status(status_cmd::StatusArgs),
    /// Generate shell completions (e.g. `dsearch completions fish`)
    Completions(CompletionsArgs),
}

#[derive(Args, Debug)]
pub struct CompletionsArgs {
    /// Target shell (fish, bash, zsh, elvish, powershell)
    #[arg(value_enum, default_value_t = Shell::Fish)]
    pub shell: Shell,
}

pub fn dispatch(cli: Cli, cfg: &AppConfig) -> Result<()> {
    // Allow diagnostic, configuration, and shell-completion commands even when
    // external tools are missing so the user can inspect or disable them.
    if !matches!(
        cli.command,
        Commands::Config(_) | Commands::Doctor(_) | Commands::Completions(_)
    ) {
        cfg.ensure_required_dependencies()?;
    }
    match cli.command {
        Commands::Config(args) => config_cmd::run(args, cfg),
        Commands::Index(args) => index_cmd::run(args, cfg),
        Commands::Query(args) => query_cmd::run(args, cfg),
        Commands::Daemon(args) => daemon_cmd::run(args, cfg),
        Commands::Doctor(args) => doctor_cmd::run(args, cfg),
        Commands::Ocr(args) => ocr_cmd::run(args, cfg),
        Commands::Calendar(args) => calendar_cmd::run(args, cfg),
        Commands::Serve => serve_cmd::run(cfg),
        Commands::Search(args) => search_cmd::run(args, cfg),
        Commands::Status(args) => status_cmd::run(args, cfg),
        Commands::Completions(args) => {
            use std::io::Write;
            let mut cmd = Cli::command();
            let mut buf = Vec::new();
            clap_complete::generate(args.shell, &mut cmd, "dsearch", &mut buf);
            let _ = std::io::stdout().write_all(&buf);
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generates_fish_shell_completions() {
        let mut cmd = Cli::command();
        let mut buf = Vec::new();
        clap_complete::generate(Shell::Fish, &mut cmd, "dsearch", &mut buf);
        let script = String::from_utf8(buf).expect("valid utf-8 fish completion script");
        assert!(script.contains("complete -c dsearch"));
        assert!(script.contains("status"));
        assert!(script.contains("doctor"));
        assert!(script.contains("completions"));
    }
}
