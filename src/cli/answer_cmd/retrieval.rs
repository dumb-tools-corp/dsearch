use crate::adapters::sqlite::knowledge::KnowledgeStore;
use crate::adapters::sqlite::repo::SqliteIndexRepository;
use crate::config::AppConfig;
use crate::domain::document::SearchHit;
use crate::error::{DsearchError, Result};
use crate::ports::repository::IndexRepository;
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::Path;

pub(super) struct RetrievedContext {
    pub sources: Vec<Value>,
    pub context: String,
}

pub(super) fn query_variants(query: &str, max_variants: usize) -> Vec<String> {
    const STOP: &[&str] = &[
        "what", "which", "where", "when", "who", "why", "how", "is", "are", "was", "were", "the",
        "a", "an", "in", "on", "of", "for", "to", "and", "or", "with", "from", "explain",
        "describe", "define", "tell", "me", "about",
    ];
    let mut variants = Vec::new();
    let mut seen = HashSet::new();
    let cleaned: Vec<String> = query
        .split(|ch: char| !ch.is_alphanumeric())
        .filter(|word| word.chars().count() >= 3)
        .map(str::to_lowercase)
        .filter(|word| !STOP.contains(&word.as_str()))
        .collect();

    let mut push = |value: String| {
        let value = value.trim().to_string();
        if value.chars().count() >= 3 && seen.insert(value.to_lowercase()) {
            variants.push(value);
        }
    };

    push(query.to_string());
    if !cleaned.is_empty() {
        push(cleaned.join(" "));
        for pair in cleaned.windows(2).take(3) {
            push(pair.join(" "));
        }
        if cleaned.len() > 2 {
            push(cleaned[0].clone());
        }
    }
    drop(push);
    variants.truncate(max_variants);
    variants
}

fn passage_key(hit: &SearchHit) -> String {
    format!("{}#{}", hit.path, hit.page.unwrap_or(0))
}

pub(super) fn retrieve_context(
    cfg: &AppConfig,
    query: &str,
    limit: usize,
) -> Result<RetrievedContext> {
    let answer_cfg = &cfg.settings.answer;
    let repo = SqliteIndexRepository::open(&cfg.db_path)?;
    let variants = query_variants(query, answer_cfg.max_query_variants);
    let mut candidates: HashMap<String, (SearchHit, usize, usize)> = HashMap::new();

    // Search individual PDF pages, not just one best page per PDF. This is
    // essential when a definition appears in lecture notes far from the title.
    for variant in &variants {
        let page_hits = if cfg.settings.indexing.pdf.enabled {
            repo.search_pdf_passages(variant, answer_cfg.candidate_limit)?
        } else {
            Vec::new()
        };
        for (rank, hit) in page_hits.into_iter().enumerate() {
            let key = passage_key(&hit);
            let entry = candidates
                .entry(key)
                .or_insert_with(|| (hit.clone(), 0, rank));
            entry.1 += 1;
            entry.2 = entry.2.min(rank);
            if hit.snippet.len() > entry.0.snippet.len() {
                entry.0.snippet = hit.snippet;
            }
        }

        // Also retrieve ordinary indexed text documents (Markdown, TXT, DOCX
        // extracts, etc.). PDFs are handled by the page-level index above.
        let text_hits = repo.search(variant, answer_cfg.candidate_limit, "all")?;
        for (rank, hit) in text_hits.into_iter().enumerate() {
            if hit.is_dir
                || hit.source == "image"
                || Path::new(&hit.path)
                    .extension()
                    .and_then(|ext| ext.to_str())
                    .map(|ext| {
                        matches!(
                            ext.to_ascii_lowercase().as_str(),
                            "pdf" | "png" | "jpg" | "jpeg" | "webp" | "gif" | "bmp"
                        )
                    })
                    .unwrap_or(false)
                || hit.snippet.trim().is_empty()
                || (hit.coverage < 0.5 && !hit.phrase)
            {
                continue;
            }
            let key = passage_key(&hit);
            let entry = candidates
                .entry(key)
                .or_insert_with(|| (hit.clone(), 0, rank));
            entry.1 += 1;
            entry.2 = entry.2.min(rank);
            if hit.snippet.len() > entry.0.snippet.len() {
                entry.0.snippet = hit.snippet;
            }
        }
    }

    let mut ranked: Vec<_> = candidates.into_values().collect();
    ranked.sort_by(|a, b| {
        b.1.cmp(&a.1)
            .then_with(|| a.2.cmp(&b.2))
            .then_with(|| b.0.coverage.total_cmp(&a.0.coverage))
            .then_with(|| b.0.score.total_cmp(&a.0.score))
    });
    ranked.truncate(limit);

    let mut sources = Vec::new();
    let mut context = String::new();
    for (index, (hit, _, _)) in ranked.into_iter().enumerate() {
        let id = index + 1;
        let location = hit
            .page
            .map(|page| format!("page {page}"))
            .or_else(|| hit.line.map(|line| format!("line {line}")))
            .unwrap_or_else(|| "indexed text".to_string());
        let snippet: String = hit
            .snippet
            .chars()
            .take(answer_cfg.context_chars_per_passage)
            .collect();
        if snippet.trim().is_empty() {
            continue;
        }
        context.push_str(&format!(
            "[{id}] {} ({location})\n{}\n\n",
            hit.path, snippet
        ));
        sources.push(json!({
            "id": id,
            "path": hit.path,
            "name": hit.name,
            "page": hit.page,
            "line": hit.line,
            "snippet": snippet
        }));
    }

    // Include saved web articles when the local file index did not fill the
    // configured retrieval budget. Captured pages remain offline and searchable.
    if sources.len() < limit {
        let knowledge = KnowledgeStore::open(&cfg.db_path).map_err(|error| {
            DsearchError::Config(format!("could not open saved knowledge: {error}"))
        })?;
        let remaining = limit.saturating_sub(sources.len());
        for page in knowledge.search_web_pages(query, remaining)? {
            let id = sources
                .iter()
                .filter_map(|source| source.get("id").and_then(Value::as_u64))
                .max()
                .unwrap_or(0)
                + 1;
            let snippet: String = page
                .content
                .chars()
                .take(answer_cfg.context_chars_per_passage)
                .collect();
            if snippet.trim().is_empty() {
                continue;
            }
            context.push_str(&format!(
                "[{id}] {} ({})\n{}\n\n",
                page.title, page.url, snippet
            ));
            sources.push(json!({
                "id": id,
                "kind": "web_page",
                "path": "",
                "name": page.title,
                "url": page.url,
                "page": null,
                "line": null,
                "snippet": snippet
            }));
        }
    }

    Ok(RetrievedContext { sources, context })
}
