use crate::adapters::ml::embeddings::FastEmbedProvider;
use crate::adapters::sqlite::repo::SqliteIndexRepository;
use crate::application::query_service::{
    format_hit_plain, unified_search, QueryService, UnifiedSearchHit,
};
use crate::config::AppConfig;
use crate::domain::search::filters::{mtime_seconds, ParsedQuery};
use crate::domain::search::ranker::{collapse_whitespace, format_score_explanation};
use crate::error::{DsearchError, Result};
use clap::Args;
use std::io::IsTerminal;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

#[derive(Args, Debug)]
pub struct SearchArgs {
    /// Search query (supports inline filters: type:, source:, after:YYYY-MM)
    pub query: Option<String>,
    /// Find visually similar images using a local image as the query
    #[arg(long)]
    pub image: Option<PathBuf>,
    /// Maximum number of results to display
    #[arg(short = 'n', long)]
    pub limit: Option<usize>,
    /// Restrict file search to "all", "files" (filename/path), or "content"
    #[arg(short = 'm', long, default_value = "all")]
    pub mode: String,
    /// Augment lexical search with local MiniLM and shared CLIP vectors
    #[arg(long)]
    pub semantic: bool,
    /// Disable semantic retrieval even when enabled in config
    #[arg(long)]
    pub no_semantic: bool,
    /// Show TF-IDF, BM25, trigram, and vector score breakdowns
    #[arg(long)]
    pub explain: bool,
    /// Plain tab-separated output (`path\tkind\ttitle\tsnippet`) for piping into fzf
    #[arg(long)]
    pub plain: bool,
    /// Emit raw JSON instead of human-readable terminal output
    #[arg(long)]
    pub json: bool,
    /// Disable ANSI colors even when writing to a terminal
    #[arg(long)]
    pub no_color: bool,
}

pub fn run(args: SearchArgs, cfg: &AppConfig) -> Result<()> {
    let started = Instant::now();
    let limit = args
        .limit
        .unwrap_or(cfg.settings.search.default_limit)
        .clamp(1, 100);
    let semantic = !args.no_semantic && (args.semantic || cfg.settings.indexing.embeddings_enabled);
    let color =
        !args.no_color && std::env::var_os("NO_COLOR").is_none() && std::io::stdout().is_terminal();

    if let Some(image_path) = args.image.as_deref() {
        if args.query.is_some() {
            return Err(DsearchError::InvalidInput(
                "provide either a text query or --image, not both".into(),
            ));
        }
        if !cfg.db_path.exists() {
            if args.json {
                println!("[]");
            } else if !args.plain {
                println!("Index not initialized yet. Run `dsearch index sync` first.");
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
        let mut hits = service.search_image(image_path, limit)?;
        if !args.explain {
            for h in &mut hits {
                h.explain = None;
            }
        }
        if args.json {
            println!("{}", serde_json::to_string_pretty(&hits)?);
            return Ok(());
        }
        if args.plain {
            for h in &hits {
                println!("{}", format_hit_plain(h, args.explain));
            }
            return Ok(());
        }
        let unified: Vec<UnifiedSearchHit> = hits
            .into_iter()
            .map(|h| UnifiedSearchHit {
                kind: if h.is_dir {
                    "dir"
                } else if h.source == "image" {
                    "image"
                } else {
                    "file"
                }
                .into(),
                id: h.path.clone(),
                title: h.name,
                path: h.path,
                source: h.source,
                snippet: h.snippet,
                score: h.score,
                url: None,
                page: h.page,
                line: h.line,
                updated_at: h.mtime.map(mtime_seconds),
                size: h.size,
                is_dir: h.is_dir,
                preview: h.preview,
                explain: h.explain,
            })
            .collect();
        print_human_results(
            &unified,
            &format!("image:{}", image_path.display()),
            &[],
            args.explain,
            color,
            started.elapsed(),
        );
        return Ok(());
    }

    let raw_query = args.query.as_deref().unwrap_or("").trim();
    if raw_query.is_empty() {
        return Err(DsearchError::InvalidInput(
            "provide a search query or --image PATH".into(),
        ));
    }

    let parsed = ParsedQuery::parse(raw_query);
    let results = if args.mode == "all" {
        unified_search(cfg, raw_query, limit, semantic, args.explain)?
    } else if !cfg.db_path.exists() {
        Vec::new()
    } else {
        let repo = SqliteIndexRepository::open(&cfg.db_path)?;
        let embeddings = FastEmbedProvider::with_idle_timeout(
            cfg.models_dir.clone(),
            cfg.inference_threads,
            Duration::from_secs(cfg.settings.resources.model_idle_timeout_seconds),
        );
        let service = QueryService::new(&repo, &embeddings);
        service
            .search_parsed(&parsed, limit, &args.mode, semantic)?
            .into_iter()
            .map(|h| UnifiedSearchHit {
                kind: if h.is_dir {
                    "dir"
                } else if h.source == "image" {
                    "image"
                } else {
                    "file"
                }
                .into(),
                id: h.path.clone(),
                title: h.name,
                path: h.path,
                source: h.source,
                snippet: h.snippet,
                score: h.score,
                url: None,
                page: h.page,
                line: h.line,
                updated_at: h.mtime.map(mtime_seconds),
                size: h.size,
                is_dir: h.is_dir,
                preview: h.preview,
                explain: args.explain.then_some(h.explain).flatten(),
            })
            .collect()
    };

    if args.json {
        println!("{}", serde_json::to_string_pretty(&results)?);
        return Ok(());
    }
    if args.plain {
        for hit in &results {
            println!("{}", hit.to_plain_line(args.explain));
        }
        return Ok(());
    }

    let highlight_terms: Vec<String> = parsed
        .text
        .split_whitespace()
        .map(|t| {
            t.trim_matches(|c: char| !c.is_alphanumeric())
                .to_ascii_lowercase()
        })
        .filter(|t| t.chars().count() >= 2)
        .collect();

    print_human_results(
        &results,
        raw_query,
        &highlight_terms,
        args.explain,
        color,
        started.elapsed(),
    );
    Ok(())
}

fn shorten_home(path: &str) -> String {
    if let Some(home) = std::env::var_os("HOME") {
        let home_str = home.to_string_lossy();
        if let Some(rest) = path.strip_prefix(home_str.as_ref()) {
            if rest.is_empty() || rest.starts_with('/') {
                return format!("~{rest}");
            }
        }
    }
    path.to_string()
}

fn human_size(bytes: u64) -> String {
    const UNITS: [&str; 5] = ["B", "KB", "MB", "GB", "TB"];
    let mut val = bytes as f64;
    let mut idx = 0;
    while val >= 1024.0 && idx + 1 < UNITS.len() {
        val /= 1024.0;
        idx += 1;
    }
    if idx == 0 {
        format!("{bytes} B")
    } else if val >= 10.0 {
        format!("{val:.0} {}", UNITS[idx])
    } else {
        format!("{val:.1} {}", UNITS[idx])
    }
}

fn compact_snippet(raw: &str, max_chars: usize) -> String {
    let clean = collapse_whitespace(raw);
    if clean.is_empty() {
        return String::new();
    }
    let count = clean.chars().count();
    if count <= max_chars {
        clean
    } else {
        let mut out: String = clean.chars().take(max_chars.saturating_sub(1)).collect();
        while out.ends_with(' ') {
            out.pop();
        }
        out.push('…');
        out
    }
}

fn highlight_snippet(snippet: &str, terms: &[String], color: bool) -> String {
    if !color || terms.is_empty() || snippet.is_empty() {
        return snippet.to_string();
    }
    let mut out = String::with_capacity(snippet.len() + 32);
    for (idx, word) in snippet.split(' ').enumerate() {
        if idx > 0 {
            out.push(' ');
        }
        let clean = word
            .trim_matches(|c: char| !c.is_alphanumeric())
            .to_ascii_lowercase();
        let matched = !clean.is_empty()
            && terms
                .iter()
                .any(|t| clean == *t || (t.len() >= 4 && clean.contains(t.as_str())));
        if matched {
            out.push_str("\x1b[1;33m");
            out.push_str(word);
            out.push_str("\x1b[0m");
        } else {
            out.push_str(word);
        }
    }
    out
}

fn hit_type_label(hit: &UnifiedSearchHit) -> String {
    if hit.kind != "file" && hit.kind != "doc" {
        return hit.kind.clone();
    }
    Path::new(&hit.path)
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.to_ascii_lowercase())
        .filter(|e| !e.is_empty())
        .unwrap_or_else(|| hit.kind.clone())
}

fn print_human_results(
    results: &[UnifiedSearchHit],
    query: &str,
    highlight_terms: &[String],
    explain: bool,
    color: bool,
    elapsed: Duration,
) {
    let (bold, cyan, dim, green, reset) = if color {
        ("\x1b[1m", "\x1b[1;36m", "\x1b[2m", "\x1b[32m", "\x1b[0m")
    } else {
        ("", "", "", "", "")
    };

    if results.is_empty() {
        println!("{dim}No results found for \"{query}\".{reset}");
        return;
    }

    for (idx, hit) in results.iter().enumerate() {
        let mut badges = vec![hit_type_label(hit)];
        if let Some(page) = hit.page {
            badges.push(format!("p.{page}"));
        }
        if let Some(line) = hit.line {
            badges.push(format!("L{line}"));
        }
        if let Some(size) = hit.size {
            if size > 0 && !hit.is_dir {
                badges.push(human_size(size));
            }
        }
        if hit.score > 0.0 {
            badges.push(format!("score {:.1}", hit.score));
        }

        let title = if hit.title.trim().is_empty() {
            shorten_home(&hit.path)
        } else {
            hit.title.trim().to_string()
        };
        let location = if let Some(url) = hit.url.as_deref() {
            url.to_string()
        } else {
            shorten_home(&hit.path)
        };

        println!(
            "{cyan}{:>2}.{reset} {bold}{title}{reset}  {dim}[{}]{reset}",
            idx + 1,
            badges.join(" · ")
        );
        println!("    {green}{location}{reset}");

        let snip = compact_snippet(&hit.snippet, 160);
        if !snip.is_empty() && !snip.eq_ignore_ascii_case(&title) {
            let styled = highlight_snippet(&snip, highlight_terms, color);
            println!("    {styled}");
        }

        if explain {
            if let Some(ref b) = hit.explain {
                println!("    {dim}{}{reset}", format_score_explanation(b));
            }
        }
        println!();
    }

    let noun = if results.len() == 1 {
        "result"
    } else {
        "results"
    };
    println!(
        "{dim}{} {noun} ({} ms){reset}",
        results.len(),
        elapsed.as_millis()
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compact_snippet_collapses_newlines_and_truncates() {
        let raw = "Line one\n\n   Line two\t\tLine three ".repeat(10);
        let out = compact_snippet(&raw, 40);
        assert!(!out.contains('\n'));
        assert!(out.chars().count() <= 40);
        assert!(out.ends_with('…'));
    }

    #[test]
    fn human_size_formats_units() {
        assert_eq!(human_size(512), "512 B");
        assert_eq!(human_size(35_281), "34 KB");
        assert_eq!(human_size(2_500_000), "2.4 MB");
    }
}
