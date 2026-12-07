use crate::adapters::calendar::evolution_db::EvolutionDbStore;
use crate::adapters::calendar::ics_files::IcsFilesStore;
use crate::adapters::ml::embeddings::{FastEmbedProvider, CLIP_MODEL_ID, TEXT_MODEL_ID};
use crate::adapters::sqlite::knowledge::KnowledgeStore;
use crate::adapters::sqlite::repo::SqliteIndexRepository;
use crate::adapters::wayland::hyprland::HyprlandDesktop;
use crate::application::calendar_service::CalendarService;
use crate::config::AppConfig;
use crate::domain::document::SearchHit;
use crate::domain::search::filters::ParsedQuery;
use crate::domain::search::ranker::{format_score_explanation, round2, round3, ScoreBreakdown};
use crate::error::Result;
use crate::ports::extractor::EmbeddingProvider;
use crate::ports::repository::IndexRepository;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::time::Duration;

pub struct QueryService<'a> {
    repo: &'a dyn IndexRepository,
    embeddings: &'a dyn EmbeddingProvider,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UnifiedSearchHit {
    pub kind: String,
    pub id: String,
    pub title: String,
    pub path: String,
    pub source: String,
    pub snippet: String,
    pub score: f64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub page: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub line: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub size: Option<u64>,
    #[serde(rename = "isDir", default)]
    pub is_dir: bool,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub preview: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub explain: Option<ScoreBreakdown>,
}

impl UnifiedSearchHit {
    /// Tab-separated single-line representation suitable for piping into `fzf` or launchers.
    pub fn to_plain_line(&self, with_explain: bool) -> String {
        let target = if !self.path.is_empty() {
            self.path.as_str()
        } else if let Some(url) = self.url.as_deref() {
            url
        } else {
            self.id.as_str()
        };
        let clean = |s: &str| {
            s.replace(['\t', '\n', '\r'], " ")
                .split_whitespace()
                .collect::<Vec<_>>()
                .join(" ")
        };
        let snippet: String = clean(&self.snippet).chars().take(160).collect();
        let mut line = format!(
            "{}\t{}\t{}\t{}",
            clean(target),
            clean(&self.kind),
            clean(&self.title),
            snippet
        );
        if with_explain {
            if let Some(ref b) = self.explain {
                line.push('\t');
                line.push_str(&format_score_explanation(b));
            } else {
                line.push_str(&format!("\tscore={:.2}", self.score));
            }
        }
        line
    }
}

pub fn format_hit_plain(hit: &SearchHit, with_explain: bool) -> String {
    let clean = |s: &str| {
        s.replace(['\t', '\n', '\r'], " ")
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
    };
    let snippet: String = clean(&hit.snippet).chars().take(160).collect();
    let mut line = format!(
        "{}\t{}\t{}\t{}",
        clean(&hit.path),
        clean(&hit.source),
        clean(&hit.name),
        snippet
    );
    if with_explain {
        if let Some(ref b) = hit.explain {
            line.push('\t');
            line.push_str(&format_score_explanation(b));
        } else {
            line.push_str(&format!("\tscore={:.2}", hit.score));
        }
    }
    line
}

impl<'a> QueryService<'a> {
    pub fn new(repo: &'a dyn IndexRepository, embeddings: &'a dyn EmbeddingProvider) -> Self {
        Self { repo, embeddings }
    }

    pub fn search_image(
        &self,
        image_path: &std::path::Path,
        limit: usize,
    ) -> Result<Vec<SearchHit>> {
        let vector = self.embeddings.embed_image(image_path)?;
        self.repo
            .semantic_search(&vector, CLIP_MODEL_ID, "clip", limit.max(1))
    }

    #[allow(dead_code)]
    pub fn search(
        &self,
        query: &str,
        limit: usize,
        mode: &str,
        semantic: bool,
    ) -> Result<Vec<SearchHit>> {
        let parsed = ParsedQuery::parse(query);
        self.search_parsed(&parsed, limit, mode, semantic)
    }

    pub fn search_parsed(
        &self,
        parsed: &ParsedQuery,
        limit: usize,
        mode: &str,
        semantic: bool,
    ) -> Result<Vec<SearchHit>> {
        if !parsed.wants_files() {
            return Ok(Vec::new());
        }
        let text = parsed.text.trim();
        let has_filters = parsed.has_filters();
        let target_limit = limit.max(1);
        let fetch_limit = if has_filters {
            target_limit.saturating_mul(6).max(120)
        } else {
            target_limit
        };

        // Filter-only queries (e.g. `type:pdf after:2026-01`) list matching recent files.
        if text.chars().count() < 2 {
            if !has_filters {
                return Ok(Vec::new());
            }
            let mut recent = self.repo.list_recent_files(fetch_limit.max(200))?;
            recent.retain(|hit| parsed.matches_file(&hit.path, &hit.source, hit.mtime));
            recent.truncate(target_limit);
            return Ok(recent);
        }

        let mut hits = if !semantic || mode == "files" {
            self.repo.search(text, fetch_limit, mode)?
        } else {
            // Keep the lexical engine as a first-class retrieval channel. Semantic
            // vectors augment it; they never replace exact filename/phrase matches.
            let lexical = self
                .repo
                .search(text, fetch_limit.saturating_mul(3).max(30), mode)?;
            let mut channels = vec![lexical];

            // Semantic models are optional and downloaded on first use. A missing
            // model or transient inference failure must never disable lexical search.
            match self.embeddings.embed_document(text) {
                Ok(vector) => match self.repo.semantic_search(
                    &vector,
                    TEXT_MODEL_ID,
                    "text",
                    fetch_limit.saturating_mul(5).max(50),
                ) {
                    Ok(hits) => channels.push(hits),
                    Err(error) => eprintln!("dsearch: text-vector search unavailable: {error}"),
                },
                Err(error) => eprintln!("dsearch: text embeddings unavailable: {error}"),
            }

            match self.embeddings.embed_clip_text(text) {
                Ok(vector) => match self.repo.semantic_search(
                    &vector,
                    CLIP_MODEL_ID,
                    "clip",
                    fetch_limit.saturating_mul(5).max(50),
                ) {
                    Ok(hits) => channels.push(hits),
                    Err(error) => eprintln!("dsearch: cross-modal search unavailable: {error}"),
                },
                Err(error) => eprintln!("dsearch: CLIP text encoder unavailable: {error}"),
            }

            reciprocal_rank_fusion(channels, fetch_limit)
        };

        if has_filters {
            hits.retain(|hit| parsed.matches_file(&hit.path, &hit.source, hit.mtime));
        }
        hits.truncate(target_limit);
        Ok(hits)
    }
}

/// Shared unified search across files, saved knowledge (web pages, conversations,
/// answers), and local calendars, applying inline filters consistently across
/// CLI commands (`query`, `search`) and HTTP APIs (`/api/search`, `/api/launcher`).
pub fn unified_search(
    cfg: &AppConfig,
    raw_query: &str,
    limit: usize,
    semantic: bool,
    include_explain: bool,
) -> Result<Vec<UnifiedSearchHit>> {
    let parsed = ParsedQuery::parse(raw_query);
    let limit = limit.clamp(1, 100);
    let mut results: Vec<UnifiedSearchHit> = Vec::new();

    // 1. Calendar search when `in:calendar`, `type:calendar`, or `source:calendar` is present.
    if parsed.wants_calendar() {
        let ics_store = IcsFilesStore::new(cfg.ics_globs.clone());
        let evo_store = EvolutionDbStore::new(cfg.evolution_db_globs.clone());
        let desktop = HyprlandDesktop;
        let cal = CalendarService::new(
            vec![&ics_store, &evo_store],
            &desktop,
            cfg.default_event_duration_mins,
        );
        let from = parsed.after_date_prefix.as_deref();
        if let Ok(events) = cal.list_upcoming(from, 365) {
            for ev in events {
                if !parsed.matches_calendar_event(&ev.title, &ev.start) {
                    continue;
                }
                let when = if ev.all_day {
                    format!("{} (all day)", ev.start.get(..10).unwrap_or(&ev.start))
                } else {
                    format!("{} → {}", ev.start, ev.end)
                };
                results.push(UnifiedSearchHit {
                    kind: "calendar".into(),
                    id: format!("cal:{}:{}", ev.start, ev.title),
                    title: ev.title.clone(),
                    path: ev.start.clone(),
                    source: "calendar".into(),
                    snippet: when,
                    score: 100.0,
                    url: None,
                    page: None,
                    line: None,
                    updated_at: None,
                    size: None,
                    is_dir: false,
                    preview: String::new(),
                    explain: include_explain.then(|| ScoreBreakdown {
                        final_score: 100.0,
                        coverage: 1.0,
                        coverage_multiplier: 1.0,
                        channels: vec!["calendar".into()],
                        ..ScoreBreakdown::default()
                    }),
                });
                if results.len() >= limit {
                    break;
                }
            }
        }
    }

    if !cfg.db_path.exists() {
        results.truncate(limit);
        return Ok(results);
    }

    // 2. Saved knowledge (web pages, conversations, saved AI answers).
    if parsed.wants_knowledge() && (!parsed.text.trim().is_empty() || parsed.has_filters()) {
        if let Ok(knowledge) = KnowledgeStore::open(&cfg.db_path) {
            let fetch = if parsed.has_filters() {
                limit.saturating_mul(4).min(100)
            } else {
                limit
            };
            let saved_res = if parsed.text.trim().is_empty() {
                knowledge.list_recent_knowledge(fetch)
            } else {
                knowledge.search_saved_knowledge(&parsed.text, fetch)
            };
            if let Ok(saved) = saved_res {
                for (rank, hit) in saved.into_iter().enumerate() {
                    if !parsed.matches_knowledge(&hit.kind, hit.url.as_deref(), hit.updated_at) {
                        continue;
                    }
                    let score = round2(500.0 / (1.0 + rank as f64 * 0.25));
                    results.push(UnifiedSearchHit {
                        kind: hit.kind.clone(),
                        id: hit.id.clone(),
                        title: hit.title,
                        path: hit.url.clone().unwrap_or_else(|| hit.id.clone()),
                        source: hit.kind.clone(),
                        snippet: hit.snippet,
                        score,
                        url: hit.url,
                        page: None,
                        line: None,
                        updated_at: Some(hit.updated_at),
                        size: None,
                        is_dir: false,
                        preview: String::new(),
                        explain: include_explain.then(|| ScoreBreakdown {
                            bm25_points: score,
                            final_score: score,
                            coverage: 1.0,
                            coverage_multiplier: 1.0,
                            channels: vec![format!("knowledge:{}", hit.kind)],
                            ..ScoreBreakdown::default()
                        }),
                    });
                }
            }
        }
    }

    // 3. Local indexed files (sparse TF-IDF + FTS5 BM25 + optional dense vectors).
    if parsed.wants_files() {
        let repo = SqliteIndexRepository::open(&cfg.db_path)?;
        let embeddings = FastEmbedProvider::with_idle_timeout(
            cfg.models_dir.clone(),
            cfg.inference_threads,
            Duration::from_secs(cfg.settings.resources.model_idle_timeout_seconds),
        );
        let service = QueryService::new(&repo, &embeddings);
        let mut files = service.search_parsed(&parsed, limit, "all", semantic)?;
        let note_bin = cfg.settings.indexing.notes.binary.as_str();
        for hit in &mut files {
            if hit.preview.is_empty() && !hit.is_dir {
                let p = std::path::Path::new(&hit.path);
                if hit.page.is_some()
                    || crate::adapters::fs::text_extract::is_note_document_path(p)
                    || crate::adapters::fs::text_extract::is_office_document_path(p)
                {
                    if let Some(preview) = crate::adapters::fs::text_extract::render_document_preview(
                        p,
                        hit.page,
                        &cfg.state_dir,
                        note_bin,
                    ) {
                        hit.preview = preview;
                    }
                }
            }
        }
        for hit in files {
            let explain = if include_explain { hit.explain } else { None };
            results.push(UnifiedSearchHit {
                kind: if hit.source == "image" {
                    "image".into()
                } else {
                    "file".into()
                },
                id: hit.path.clone(),
                title: hit.name,
                path: hit.path,
                source: hit.source,
                snippet: hit.snippet,
                score: hit.score,
                url: None,
                page: hit.page,
                line: hit.line,
                updated_at: hit.mtime,
                size: hit.size,
                is_dir: hit.is_dir,
                preview: hit.preview,
                explain,
            });
        }
    }

    results.sort_by(|a, b| b.score.total_cmp(&a.score));
    results.truncate(limit);
    Ok(results)
}

fn reciprocal_rank_fusion(channels: Vec<Vec<SearchHit>>, limit: usize) -> Vec<SearchHit> {
    const K: f64 = 60.0;
    let mut fused: HashMap<String, (SearchHit, f64)> = HashMap::new();
    for channel in channels {
        for (rank, hit) in channel.into_iter().enumerate() {
            let contribution = 1.0 / (K + rank as f64 + 1.0);
            let entry = fused
                .entry(hit.path.clone())
                .or_insert_with(|| (hit.clone(), 0.0));
            entry.1 += contribution;
            if entry.0.snippet.is_empty() && !hit.snippet.is_empty() {
                entry.0.snippet = hit.snippet;
            }
            if entry.0.preview.is_empty() && !hit.preview.is_empty() {
                entry.0.preview = hit.preview;
            }
            if entry.0.page.is_none() && hit.page.is_some() {
                entry.0.page = hit.page;
            }
            if entry.0.line.is_none() && hit.line.is_some() {
                entry.0.line = hit.line;
            }
            if entry.0.mtime.is_none() {
                entry.0.mtime = hit.mtime;
            }
            if entry.0.size.is_none() {
                entry.0.size = hit.size;
            }
            entry.0.vec = entry.0.vec.max(hit.vec);
            entry.0.fts = entry.0.fts.max(hit.fts);
            entry.0.phrase |= hit.phrase;

            if let Some(incoming) = hit.explain {
                let target = entry.0.explain.get_or_insert_with(ScoreBreakdown::default);
                target.tfidf_cosine = target.tfidf_cosine.max(incoming.tfidf_cosine);
                target.tfidf_points = target.tfidf_points.max(incoming.tfidf_points);
                target.bm25_raw = target.bm25_raw.max(incoming.bm25_raw);
                target.bm25_points = target.bm25_points.max(incoming.bm25_points);
                target.and_bonus = target.and_bonus.max(incoming.and_bonus);
                target.coverage = target.coverage.max(incoming.coverage);
                target.coverage_multiplier =
                    target.coverage_multiplier.max(incoming.coverage_multiplier);
                target.filename_bonus = target.filename_bonus.max(incoming.filename_bonus);
                target.phrase_bonus = target.phrase_bonus.max(incoming.phrase_bonus);
                target.dense_vector_sim = target.dense_vector_sim.max(incoming.dense_vector_sim);
                for ch in incoming.channels {
                    if !target.channels.contains(&ch) {
                        target.channels.push(ch);
                    }
                }
            }
        }
    }
    let mut results: Vec<SearchHit> = fused
        .into_values()
        .map(|(mut hit, rrf)| {
            let final_score = round2(rrf * 10_000.0);
            hit.score = final_score;
            if let Some(ref mut explain) = hit.explain {
                explain.rrf_score = round3(rrf * 1000.0) / 1000.0;
                explain.final_score = final_score;
            }
            hit
        })
        .collect();
    results.sort_by(|a, b| b.score.total_cmp(&a.score));
    results.truncate(limit.max(1));
    results
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hit(path: &str) -> SearchHit {
        SearchHit {
            path: path.into(),
            name: path.into(),
            source: "doc".into(),
            score: 0.0,
            vec: 0.0,
            fts: 0.0,
            coverage: 0.0,
            phrase: false,
            snippet: String::new(),
            is_dir: false,
            page: None,
            line: None,
            preview: String::new(),
            mtime: None,
            size: None,
            explain: None,
        }
    }

    #[test]
    fn rrf_rewards_documents_found_by_multiple_channels() {
        let fused = reciprocal_rank_fusion(
            vec![
                vec![hit("shared"), hit("lexical-only")],
                vec![hit("shared"), hit("semantic-only")],
            ],
            10,
        );
        assert_eq!(fused[0].path, "shared");
    }

    #[test]
    fn rrf_preserves_unique_candidates() {
        let fused = reciprocal_rank_fusion(vec![vec![hit("one")], vec![hit("two")]], 10);
        assert_eq!(fused.len(), 2);
    }

    #[test]
    fn rrf_merges_explain_breakdowns_across_lexical_and_vector_channels() {
        let mut lex = hit("doc.md");
        lex.explain = Some(ScoreBreakdown {
            tfidf_cosine: 0.72,
            tfidf_points: 864.0,
            bm25_raw: 4.5,
            bm25_points: 135.0,
            channels: vec!["tfidf".into(), "bm25".into()],
            ..ScoreBreakdown::default()
        });
        let mut vec_hit = hit("doc.md");
        vec_hit.explain = Some(ScoreBreakdown {
            dense_vector_sim: 0.88,
            channels: vec!["vector:text".into()],
            ..ScoreBreakdown::default()
        });
        let fused = reciprocal_rank_fusion(vec![vec![lex], vec![vec_hit]], 5);
        let explain = fused[0].explain.as_ref().unwrap();
        assert_eq!(explain.tfidf_cosine, 0.72);
        assert_eq!(explain.bm25_raw, 4.5);
        assert_eq!(explain.dense_vector_sim, 0.88);
        assert!(explain.channels.contains(&"tfidf".to_string()));
        assert!(explain.channels.contains(&"vector:text".to_string()));
        assert!(explain.rrf_score > 0.0);
    }
}
