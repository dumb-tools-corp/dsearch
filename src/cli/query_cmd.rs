use crate::adapters::ml::embeddings::FastEmbedProvider;
use crate::adapters::sqlite::repo::SqliteIndexRepository;
use crate::application::query_service::{format_hit_plain, QueryService};
use crate::config::AppConfig;
use crate::domain::search::filters::ParsedQuery;
use crate::error::Result;
use clap::Args;
use std::path::PathBuf;
use std::time::Duration;

#[derive(Args, Debug)]
pub struct QueryArgs {
    /// Search query string (supports inline filters: type:, source:, after:YYYY-MM)
    pub query: Option<String>,
    /// Search visually similar images using a local image as the query.
    #[arg(long)]
    pub image: Option<PathBuf>,
    /// Maximum number of ranked hits to return
    #[arg(long)]
    pub limit: Option<usize>,
    /// Restrict results to "all", "files" (filename/path), or "content" (body/OCR/caption)
    #[arg(long, default_value = "all")]
    pub mode: String,
    /// Augment lexical search with local MiniLM and shared CLIP vectors.
    #[arg(long)]
    pub semantic: bool,
    /// Disable semantic retrieval even when it is enabled in config.
    #[arg(long)]
    pub no_semantic: bool,
    /// Display TF-IDF/BM25 vs. vector score breakdowns for each hit
    #[arg(long)]
    pub explain: bool,
    /// Plain tab-separated output (`path\tkind\ttitle\tsnippet`) for piping into fzf/launchers
    #[arg(long)]
    pub plain: bool,
}

pub fn run(args: QueryArgs, cfg: &AppConfig) -> Result<()> {
    let limit = args.limit.unwrap_or(cfg.settings.search.default_limit);
    let semantic = !args.no_semantic && (args.semantic || cfg.settings.indexing.embeddings_enabled);

    if let Some(query) = args.query.as_deref() {
        if args.image.is_some() {
            return Err(crate::error::DsearchError::InvalidInput(
                "provide either a text query or --image, not both".into(),
            ));
        }
        let parsed = ParsedQuery::parse(query);
        if !cfg.db_path.exists() {
            if !args.plain {
                println!("[]");
            }
            return Ok(());
        }
        let repo = SqliteIndexRepository::open(&cfg.db_path)?;
        let embeddings = FastEmbedProvider::with_idle_timeout(
            cfg.models_dir.clone(),
            cfg.inference_threads,
            Duration::from_secs(cfg.settings.resources.model_idle_timeout_seconds),
        );
        let service = QueryService::new(&repo, &embeddings);
        let mut hits = service.search_parsed(&parsed, limit, &args.mode, semantic)?;
        if !args.plain {
            let note_bin = cfg.settings.indexing.notes.binary.as_str();
            for hit in &mut hits {
                if hit.preview.is_empty() && !hit.is_dir {
                    let p = std::path::Path::new(&hit.path);
                    if hit.page.is_some()
                        || crate::adapters::fs::text_extract::is_note_document_path(p)
                        || crate::adapters::fs::text_extract::is_office_document_path(p)
                    {
                        if let Some(preview) =
                            crate::adapters::fs::text_extract::render_document_preview(
                                p,
                                hit.page,
                                &cfg.state_dir,
                                note_bin,
                            )
                        {
                            hit.preview = preview;
                        }
                    }
                }
            }
        }
        if !args.explain {
            for hit in &mut hits {
                hit.explain = None;
            }
        }
        if args.plain {
            for hit in &hits {
                println!("{}", format_hit_plain(hit, args.explain));
            }
        } else {
            println!("{}", serde_json::to_string(&hits)?);
        }
        return Ok(());
    }

    if let Some(image) = args.image.as_deref() {
        if !cfg.db_path.exists() {
            if !args.plain {
                println!("[]");
            }
            return Ok(());
        }
        let repo = SqliteIndexRepository::open(&cfg.db_path)?;
        let embeddings = FastEmbedProvider::with_idle_timeout(
            cfg.models_dir.clone(),
            cfg.inference_threads,
            Duration::from_secs(cfg.settings.resources.model_idle_timeout_seconds),
        );
        let service = QueryService::new(&repo, &embeddings);
        let mut hits = service.search_image(image, limit)?;
        if !args.explain {
            for hit in &mut hits {
                hit.explain = None;
            }
        }
        if args.plain {
            for hit in &hits {
                println!("{}", format_hit_plain(hit, args.explain));
            }
        } else {
            println!("{}", serde_json::to_string(&hits)?);
        }
        return Ok(());
    }

    Err(crate::error::DsearchError::InvalidInput(
        "provide a text query or --image PATH".into(),
    ))
}
