use crate::application::query_service::unified_search;
use crate::config::AppConfig;
use crate::error::{DsearchError, Result};
use clap::Args;

#[derive(Args, Debug)]
pub struct SearchArgs {
    /// Search files, saved articles, conversations, answers and calendars (supports type:, source:, in:calendar, after:YYYY-MM)
    pub query: String,
    /// Maximum number of results to return
    #[arg(long)]
    pub limit: Option<usize>,
    /// Augment lexical search with local MiniLM and shared CLIP vectors
    #[arg(long)]
    pub semantic: bool,
    /// Disable semantic retrieval even when enabled in config
    #[arg(long)]
    pub no_semantic: bool,
    /// Display TF-IDF/BM25 vs. vector score breakdowns for each hit
    #[arg(long)]
    pub explain: bool,
    /// Plain tab-separated output (`path\tkind\ttitle\tsnippet`) for piping into fzf/launchers
    #[arg(long)]
    pub plain: bool,
}

pub fn run(args: SearchArgs, cfg: &AppConfig) -> Result<()> {
    let query = args.query.trim();
    if query.is_empty() {
        return Err(DsearchError::InvalidInput(
            "search query cannot be empty".into(),
        ));
    }

    let limit = args
        .limit
        .unwrap_or(cfg.settings.search.default_limit)
        .clamp(1, 100);
    let semantic = !args.no_semantic && (args.semantic || cfg.settings.indexing.embeddings_enabled);
    let results = unified_search(cfg, query, limit, semantic, args.explain)?;

    if args.plain {
        for hit in &results {
            println!("{}", hit.to_plain_line(args.explain));
        }
    } else {
        println!("{}", serde_json::to_string(&results)?);
    }
    Ok(())
}
