use super::SqliteIndexRepository;
use crate::adapters::fs::text_extract::is_plain_text_path;
use crate::domain::document::{is_image_extension, SearchHit};
use crate::domain::search::ranker::{
    apply_phrase_bonus, best_pdf_page, collapse_whitespace, compute_lexical_breakdown,
    inspect_passage_and_phrase, locate_match_line, round2, round3, score_filename_match,
    similarity_ratio, ScoreBreakdown,
};
use crate::domain::search::tokenizer::tokenize_content;
use crate::error::Result;
use rusqlite::{params, Connection, OptionalExtension};
use serde::Serialize;
use std::collections::{HashMap, HashSet};
use std::path::Path;

#[derive(Debug, Clone, Serialize)]
pub struct FilePreviewRecord {
    pub path: String,
    pub title: String,
    pub mtime: i64,
    pub size: u64,
    pub is_dir: bool,
    pub excerpt: String,
    pub ocr_text: String,
    pub caption_text: String,
}

impl SqliteIndexRepository {
    /// Retrieve individual PDF pages for grounded RAG answers. Unlike ordinary
    /// launcher search, this returns multiple matching pages from one document.
    pub fn search_pdf_passages(&self, query: &str, limit: usize) -> Result<Vec<SearchHit>> {
        let tokens = tokenize_content(query);
        let mut seen = HashSet::new();
        let unique: Vec<String> = tokens
            .into_iter()
            .filter(|token| token.chars().count() >= 3 && seen.insert(token.clone()))
            .take(8)
            .collect();
        if unique.is_empty() {
            return Ok(Vec::new());
        }

        let fts_query = unique
            .iter()
            .map(|token| format!("\"{}\"*", token.replace('"', "")))
            .collect::<Vec<_>>()
            .join(" AND ");

        let conn = self.connect()?;
        let mut stmt = conn.prepare(
            "SELECT path, page_no, bm25(pdf_pages_fts) AS rank,
                    snippet(pdf_pages_fts, 2, '', '', '…', 36) AS snip
             FROM pdf_pages_fts
             WHERE pdf_pages_fts MATCH ?1
             ORDER BY rank
             LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![fts_query, limit.max(1) as i64], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, f64>(2)?,
                row.get::<_, Option<String>>(3)?,
            ))
        })?;

        let mut hits = Vec::new();
        for row in rows {
            let (path, page, rank, snippet) = row?;
            let name = Path::new(&path)
                .file_name()
                .and_then(|value| value.to_str())
                .unwrap_or(&path)
                .to_string();
            hits.push(SearchHit {
                path,
                name,
                source: "doc".into(),
                score: (-rank).max(0.0),
                vec: 0.0,
                fts: (-rank).max(0.0),
                coverage: 1.0,
                phrase: false,
                snippet: collapse_whitespace(snippet.as_deref().unwrap_or("")),
                is_dir: false,
                page: Some(page),
                line: None,
                preview: String::new(),
                mtime: None,
                size: None,
                explain: None,
            });
        }
        Ok(hits)
    }

    pub fn load_file_preview(&self, path: &str) -> Result<Option<FilePreviewRecord>> {
        let conn = self.connect()?;
        let row: Option<(String, i64, i64, i64, String, String, String, String)> = conn
            .query_row(
                "SELECT f.path, f.mtime, f.size, f.is_dir,
                        COALESCE(files_fts.title, ''),
                        COALESCE(substr(files_fts.body, 1, 6000), ''),
                        COALESCE(ic.ocr_text, ''),
                        COALESCE(ic.caption_text, '')
                 FROM files f
                 LEFT JOIN files_fts ON files_fts.path = f.path
                 LEFT JOIN image_cache ic ON ic.path = f.path
                 WHERE f.path = ?1",
                params![path],
                |r| {
                    Ok((
                        r.get(0)?,
                        r.get(1)?,
                        r.get(2)?,
                        r.get(3)?,
                        r.get(4)?,
                        r.get(5)?,
                        r.get(6)?,
                        r.get(7)?,
                    ))
                },
            )
            .optional()?;
        Ok(row.map(
            |(p, mtime, size, is_dir, title, body, ocr_text, caption_text)| {
                let fallback_title = Path::new(&p)
                    .file_name()
                    .and_then(|n| n.to_str())
                    .unwrap_or(&p)
                    .to_string();
                FilePreviewRecord {
                    path: p,
                    title: if title.is_empty() {
                        fallback_title
                    } else {
                        title
                    },
                    mtime,
                    size: size.max(0) as u64,
                    is_dir: is_dir != 0,
                    excerpt: body,
                    ocr_text,
                    caption_text,
                }
            },
        ))
    }

    pub(super) fn list_recent_files_impl(&self, limit: usize) -> Result<Vec<SearchHit>> {
        let conn = self.connect()?;
        let mut stmt = conn.prepare(
            "SELECT f.path, f.mtime, f.size, f.is_dir,
                    COALESCE(substr(files_fts.body, 1, 220), '')
             FROM files f
             LEFT JOIN files_fts ON files_fts.path = f.path
             ORDER BY f.mtime DESC
             LIMIT ?1",
        )?;
        let rows = stmt.query_map(params![limit.clamp(1, 500) as i64], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, i64>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, i64>(3)? != 0,
                r.get::<_, String>(4)?,
            ))
        })?;
        let mut hits = Vec::new();
        for row in rows {
            let (path, mtime, size, is_dir, body) = row?;
            let is_img = !is_dir && is_image_extension(Path::new(&path));
            let name = Path::new(&path)
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or(&path)
                .to_string();
            let source = if is_dir {
                "dir"
            } else if is_img {
                "image"
            } else if !body.trim().is_empty() {
                "doc"
            } else {
                "file"
            };
            hits.push(SearchHit {
                path,
                name,
                source: source.to_string(),
                score: 1.0,
                vec: 0.0,
                fts: 0.0,
                coverage: 1.0,
                phrase: false,
                snippet: collapse_whitespace(&body),
                is_dir,
                page: None,
                line: None,
                preview: String::new(),
                mtime: Some(mtime),
                size: Some(size.max(0) as u64),
                explain: Some(ScoreBreakdown {
                    final_score: 1.0,
                    coverage: 1.0,
                    coverage_multiplier: 1.0,
                    channels: vec!["filter".into()],
                    ..ScoreBreakdown::default()
                }),
            });
        }
        Ok(hits)
    }

    pub(super) fn semantic_search_impl(
        &self,
        query_vector: &[f32],
        model_id: &str,
        modality: &str,
        limit: usize,
    ) -> Result<Vec<SearchHit>> {
        if query_vector.is_empty() || query_vector.iter().any(|v| !v.is_finite()) {
            return Ok(Vec::new());
        }
        let conn = self.connect()?;
        let mut stmt = conn.prepare(
            "SELECT ev.path, ev.dimensions, ev.vector, f.is_dir, f.mtime, f.size,
                    COALESCE(snippet(files_fts, 2, '', '', '…', 16), '')
             FROM embedding_vectors ev
             JOIN files f ON f.path = ev.path
             LEFT JOIN files_fts ON files_fts.path = ev.path
             WHERE ev.model_id = ?1 AND ev.modality = ?2",
        )?;
        let rows = stmt.query_map(params![model_id, modality], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, usize>(1)?,
                row.get::<_, Vec<u8>>(2)?,
                row.get::<_, i64>(3)? != 0,
                row.get::<_, i64>(4)?,
                row.get::<_, i64>(5)?,
                row.get::<_, String>(6)?,
            ))
        })?;
        let mut scored = Vec::new();
        let query_norm = query_vector.iter().map(|v| v * v).sum::<f32>().sqrt();
        if query_norm <= f32::EPSILON {
            return Ok(Vec::new());
        }
        for row in rows {
            let (path, dimensions, bytes, is_dir, mtime, size, snippet) = row?;
            if dimensions != query_vector.len() || bytes.len() != dimensions * 4 {
                continue;
            }
            let vector: Vec<f32> = bytes
                .chunks_exact(4)
                .map(|chunk| f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]))
                .collect();
            if vector.iter().any(|v| !v.is_finite()) {
                continue;
            }
            let vector_norm = vector.iter().map(|v| v * v).sum::<f32>().sqrt();
            if vector_norm <= f32::EPSILON {
                continue;
            }
            let dot = query_vector
                .iter()
                .zip(&vector)
                .map(|(a, b)| a * b)
                .sum::<f32>();
            let similarity = (dot / (query_norm * vector_norm)).clamp(-1.0, 1.0);
            let name = Path::new(&path)
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or(&path)
                .to_string();
            let is_image = !is_dir && is_image_extension(Path::new(&path));
            let sim_f64 = f64::from(similarity);
            scored.push(SearchHit {
                path,
                name,
                source: if is_dir {
                    "dir"
                } else if is_image {
                    "image"
                } else {
                    "doc"
                }
                .into(),
                score: sim_f64,
                vec: round3(sim_f64),
                fts: 0.0,
                coverage: 1.0,
                phrase: false,
                snippet,
                is_dir,
                page: None,
                line: None,
                preview: String::new(),
                mtime: Some(mtime),
                size: Some(size.max(0) as u64),
                explain: Some(ScoreBreakdown {
                    dense_vector_sim: round3(sim_f64),
                    final_score: round3(sim_f64),
                    coverage: 1.0,
                    coverage_multiplier: 1.0,
                    channels: vec![format!("vector:{modality}")],
                    ..ScoreBreakdown::default()
                }),
            });
        }
        scored.sort_by(|a, b| b.score.total_cmp(&a.score));
        scored.truncate(limit.max(1));
        Ok(scored)
    }

    pub(super) fn search_impl(
        &self,
        query: &str,
        limit: usize,
        mode: &str,
    ) -> Result<Vec<SearchHit>> {
        let conn = self.connect()?;
        let q_tokens = tokenize_content(query);
        let q_lower = query.to_ascii_lowercase();

        let (file_meta, fname_scores) = load_filename_scores(&conn, &q_lower, &q_tokens)?;

        if mode == "files" {
            return Ok(rank_filename_only_hits(&file_meta, fname_scores, limit));
        }

        let mut seen_toks = HashSet::new();
        let unique_toks: Vec<String> = q_tokens
            .iter()
            .filter(|t| seen_toks.insert((*t).clone()))
            .cloned()
            .collect();

        let (raw_weights, term_slots) = expand_sparse_query(&conn, &q_tokens, &unique_toks)?;
        let (cos_scores, mut matched_slots) =
            score_sparse_postings(&conn, &raw_weights, &term_slots)?;
        let fts_hits = search_fts_bm25(&conn, &unique_toks, limit, &mut matched_slots);

        let total_slots = unique_toks.len().max(1) as f64;
        let mut candidates: HashSet<String> = HashSet::new();
        candidates.extend(cos_scores.keys().cloned());
        candidates.extend(fts_hits.keys().cloned());
        if mode != "content" {
            candidates.extend(fname_scores.keys().cloned());
        }

        let mut scored: Vec<SearchHit> = Vec::new();
        for path in candidates {
            let cos_sim = *cos_scores.get(&path).unwrap_or(&0.0);
            let fts_data = fts_hits.get(&path);
            let f_bonus = if mode == "content" {
                0.0
            } else {
                *fname_scores.get(&path).unwrap_or(&0.0)
            };

            if cos_sim < 0.04 && fts_data.is_none() && f_bonus <= 0.0 {
                continue;
            }

            let mut n_matched = matched_slots.get(&path).map(|s| s.len()).unwrap_or(0);
            if n_matched == 0 && (fts_data.is_some() || f_bonus > 0.0) {
                n_matched = 1;
            }

            let coverage = (n_matched as f64 / total_slots).min(1.0);
            let bm25_raw = fts_data.map(|(b, _, _)| *b).unwrap_or(0.0);
            let fts_is_and = fts_data.map(|(_, _, a)| *a).unwrap_or(false);
            let breakdown = compute_lexical_breakdown(
                cos_sim,
                bm25_raw,
                fts_data.is_some(),
                fts_is_and,
                total_slots,
                coverage,
                f_bonus,
            );
            let (is_dir, mtime, size) = file_meta.get(&path).copied().unwrap_or((false, 0, 0));
            let is_img = !is_dir && is_image_extension(Path::new(&path));
            let name = Path::new(&path)
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or(&path)
                .to_string();

            let source = if is_dir {
                "dir"
            } else if is_img {
                "image"
            } else if cos_sim >= 0.04 || fts_data.is_some() {
                "doc"
            } else {
                "file"
            };

            scored.push(SearchHit {
                path,
                name,
                source: source.to_string(),
                score: breakdown.final_score,
                vec: breakdown.tfidf_cosine,
                fts: breakdown.bm25_raw,
                coverage: breakdown.coverage,
                phrase: false,
                snippet: fts_data.map(|(_, s, _)| s.clone()).unwrap_or_default(),
                is_dir,
                page: None,
                line: None,
                preview: String::new(),
                mtime: (mtime != 0).then_some(mtime),
                size: Some(size),
                explain: Some(breakdown),
            });
        }

        scored.sort_by(|a, b| b.score.total_cmp(&a.score));
        scored.truncate(35);

        let raw_query_norm = collapse_whitespace(&q_lower);
        enrich_search_hits(&conn, &mut scored, &raw_query_norm, &q_tokens);

        scored.sort_by(|a, b| b.score.total_cmp(&a.score));
        scored.truncate(limit);

        // Only render previews for the final visible result set, never every
        // candidate PDF considered during ranking.
        let cache_dir = self.db_path.parent().unwrap_or_else(|| Path::new("."));
        for item in &mut scored {
            if item.preview.is_empty() {
                if let Some(page_no) = item.page {
                    if let Some(preview) = crate::adapters::fs::text_extract::render_pdf_page(
                        Path::new(&item.path),
                        page_no,
                        cache_dir,
                    ) {
                        item.preview = preview;
                    }
                }
            }
        }
        Ok(scored)
    }
}

type FileMetaMap = HashMap<String, (bool, i64, u64)>;

fn load_filename_scores(
    conn: &Connection,
    q_lower: &str,
    q_tokens: &[String],
) -> Result<(FileMetaMap, HashMap<String, f64>)> {
    let mut meta_map: FileMetaMap = HashMap::new();
    let mut fname_scores: HashMap<String, f64> = HashMap::new();
    let mut stmt = conn.prepare("SELECT path, is_dir, mtime, size FROM files")?;
    let rows = stmt.query_map([], |r| {
        let p: String = r.get(0)?;
        let d: i64 = r.get(1)?;
        let mt: i64 = r.get(2)?;
        let sz: i64 = r.get(3)?;
        Ok((p, d != 0, mt, sz.max(0) as u64))
    })?;
    for row in rows {
        let (p, is_dir, mtime, size) = row?;
        let name = Path::new(&p)
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or(&p);
        let f_score = score_filename_match(&p, name, q_lower, q_tokens);
        if f_score > 0.0 {
            fname_scores.insert(p.clone(), f_score);
        }
        meta_map.insert(p, (is_dir, mtime, size));
    }
    Ok((meta_map, fname_scores))
}

fn rank_filename_only_hits(
    meta_map: &FileMetaMap,
    fname_scores: HashMap<String, f64>,
    limit: usize,
) -> Vec<SearchHit> {
    let mut hits: Vec<SearchHit> = fname_scores
        .into_iter()
        .map(|(path, score)| {
            let (is_dir, mtime, size) = meta_map.get(&path).copied().unwrap_or((false, 0, 0));
            let name = Path::new(&path)
                .file_name()
                .and_then(|n| n.to_str())
                .unwrap_or(&path)
                .to_string();
            let source = if is_dir {
                "dir"
            } else if is_image_extension(Path::new(&path)) {
                "image"
            } else {
                "file"
            };
            SearchHit {
                path,
                name,
                source: source.to_string(),
                score,
                vec: 0.0,
                fts: 0.0,
                coverage: 1.0,
                phrase: false,
                snippet: String::new(),
                is_dir,
                page: None,
                line: None,
                preview: String::new(),
                mtime: (mtime != 0).then_some(mtime),
                size: Some(size),
                explain: Some(ScoreBreakdown {
                    filename_bonus: round2(score),
                    coverage: 1.0,
                    coverage_multiplier: 1.0,
                    final_score: round2(score),
                    channels: vec!["filename".into()],
                    ..ScoreBreakdown::default()
                }),
            }
        })
        .collect();
    hits.sort_by(|a, b| b.score.total_cmp(&a.score));
    hits.truncate(limit);
    hits
}

type SparseQueryWeights = (HashMap<String, f64>, HashMap<String, HashSet<String>>);

fn expand_sparse_query(
    conn: &Connection,
    q_tokens: &[String],
    unique_toks: &[String],
) -> Result<SparseQueryWeights> {
    let mut raw_weights: HashMap<String, f64> = HashMap::new();
    let mut term_slots: HashMap<String, HashSet<String>> = HashMap::new();

    for tok in unique_toks {
        let key = format!("w:{tok}");
        let exact: Option<f64> = conn
            .query_row(
                "SELECT idf FROM idf_stats WHERE term = ?1",
                params![key],
                |r| r.get(0),
            )
            .optional()?;

        if let Some(idf) = exact {
            raw_weights.insert(key.clone(), idf);
            term_slots.entry(key).or_default().insert(tok.clone());
        } else if tok.chars().count() >= 4 {
            let prefix: String = tok.chars().take(2).collect();
            let mut stmt =
                conn.prepare("SELECT term, idf FROM idf_stats WHERE term LIKE ?1 LIMIT 400")?;
            let rows = stmt.query_map(params![format!("w:{prefix}%")], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, f64>(1)?))
            })?;

            let mut scored_cands: Vec<(f64, String, f64)> = Vec::new();
            for row in rows {
                let (cand_term, idf) = row?;
                let cand_word = cand_term.strip_prefix("w:").unwrap_or(&cand_term);
                let sim = if cand_word.starts_with(tok) {
                    0.92
                } else if cand_word.chars().count().abs_diff(tok.chars().count()) > 3 {
                    continue;
                } else {
                    similarity_ratio(tok, cand_word)
                };
                if sim >= 0.78 {
                    scored_cands.push((sim, cand_term, idf));
                }
            }
            scored_cands.sort_by(|a, b| b.0.total_cmp(&a.0));
            for (sim, cand_term, idf) in scored_cands.into_iter().take(3) {
                let w = idf * 0.85 * sim;
                let entry = raw_weights.entry(cand_term.clone()).or_insert(0.0);
                if w > *entry {
                    *entry = w;
                }
                term_slots.entry(cand_term).or_default().insert(tok.clone());
            }
        }
    }

    for pair in q_tokens.windows(2) {
        let b_key = format!("b:{}_{}", pair[0], pair[1]);
        if let Some(idf) = conn
            .query_row(
                "SELECT idf FROM idf_stats WHERE term = ?1",
                params![b_key],
                |r| r.get::<_, f64>(0),
            )
            .optional()?
        {
            raw_weights.insert(b_key, idf * 1.35);
        }
    }

    let norm: f64 = raw_weights.values().map(|w| w * w).sum::<f64>().sqrt();
    if norm > 1e-12 {
        let inv = 1.0 / norm;
        for w in raw_weights.values_mut() {
            *w *= inv;
        }
    }

    Ok((raw_weights, term_slots))
}

fn score_sparse_postings(
    conn: &Connection,
    raw_weights: &HashMap<String, f64>,
    term_slots: &HashMap<String, HashSet<String>>,
) -> Result<(HashMap<String, f64>, HashMap<String, HashSet<String>>)> {
    let mut cos_scores: HashMap<String, f64> = HashMap::new();
    let mut matched_slots: HashMap<String, HashSet<String>> = HashMap::new();

    for (term, q_w) in raw_weights {
        let mut stmt = conn.prepare("SELECT path, weight FROM term_postings WHERE term = ?1")?;
        let rows = stmt.query_map(params![term], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, f64>(1)?))
        })?;
        for row in rows {
            let (path, doc_w) = row?;
            *cos_scores.entry(path.clone()).or_insert(0.0) += q_w * doc_w;
            if let Some(slots) = term_slots.get(term) {
                matched_slots
                    .entry(path)
                    .or_default()
                    .extend(slots.iter().cloned());
            }
        }
    }

    Ok((cos_scores, matched_slots))
}

fn search_fts_bm25(
    conn: &Connection,
    unique_toks: &[String],
    limit: usize,
    matched_slots: &mut HashMap<String, HashSet<String>>,
) -> HashMap<String, (f64, String, bool)> {
    let mut fts_hits: HashMap<String, (f64, String, bool)> = HashMap::new();
    let quoted: Vec<String> = unique_toks
        .iter()
        .take(10)
        .map(|t| format!("\"{t}\"*"))
        .collect();

    if quoted.is_empty() {
        return fts_hits;
    }

    let mut fts_queries = vec![(quoted.join(" AND "), true)];
    if quoted.len() > 1 {
        fts_queries.push((quoted.join(" OR "), false));
    }

    for (fts_q, is_and) in fts_queries {
        if !is_and && fts_hits.len() >= 5 {
            break;
        }
        if let Ok(mut stmt) = conn.prepare(
            "SELECT path,
                    bm25(files_fts, 10.0, 1.0) AS rank,
                    snippet(files_fts, 2, '', '', '…', 18) AS snip
             FROM files_fts
             WHERE files_fts MATCH ?1
             ORDER BY rank
             LIMIT ?2",
        ) {
            if let Ok(rows) = stmt.query_map(params![fts_q, (limit * 3) as i64], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, f64>(1)?,
                    r.get::<_, Option<String>>(2)?,
                ))
            }) {
                for row in rows.flatten() {
                    let (path, rank, snip) = row;
                    let bm25_pos = (-rank).max(0.0);
                    let clean_snip = collapse_whitespace(snip.as_deref().unwrap_or(""));
                    let update = match fts_hits.get(&path) {
                        None => true,
                        Some((_, _, prev_and)) if is_and && !*prev_and => true,
                        Some((prev_pos, _, _)) if bm25_pos > *prev_pos => true,
                        _ => false,
                    };
                    if update {
                        fts_hits.insert(path.clone(), (bm25_pos, clean_snip, is_and));
                    }
                    if is_and {
                        matched_slots
                            .entry(path)
                            .or_default()
                            .extend(unique_toks.iter().take(10).cloned());
                    }
                }
            }
        }
    }

    fts_hits
}

fn enrich_search_hits(
    conn: &Connection,
    scored: &mut [SearchHit],
    raw_query_norm: &str,
    q_tokens: &[String],
) {
    for item in scored {
        if let Ok(Some((title, body))) = conn
            .query_row(
                "SELECT title, body FROM files_fts WHERE path = ?1",
                params![item.path],
                |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
            )
            .optional()
        {
            let (phrase_hit, best_snip) =
                inspect_passage_and_phrase(&title, &body, raw_query_norm, q_tokens, &item.snippet);
            item.phrase = phrase_hit;
            item.snippet = best_snip;
            if phrase_hit {
                item.score = round2(item.score + 750.0);
                if let Some(ref mut explain) = item.explain {
                    apply_phrase_bonus(explain, 750.0);
                }
            }
            if is_plain_text_path(Path::new(&item.path)) {
                item.line = locate_match_line(&body, raw_query_norm, q_tokens).map(|n| n as i64);
            }
        }

        if item.path.to_ascii_lowercase().ends_with(".pdf") {
            if let Ok(mut stmt) = conn.prepare(
                "SELECT page_no, body, preview_path FROM pdf_pages WHERE path = ?1 ORDER BY page_no",
            ) {
                if let Ok(rows) = stmt.query_map(params![item.path], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                    ))
                }) {
                    let pages: Vec<(i64, String, String)> = rows.flatten().collect();
                    if let Some(i) = best_pdf_page(&pages, raw_query_norm, q_tokens) {
                        let (page_no, page_body, preview) = &pages[i];
                        item.page = Some(*page_no);
                        if !preview.is_empty() {
                            item.preview = preview.clone();
                        }
                        let (page_phrase, page_snip) =
                            inspect_passage_and_phrase("", page_body, raw_query_norm, q_tokens, "");
                        if !page_snip.is_empty() {
                            item.snippet = page_snip;
                        }
                        item.phrase = item.phrase || page_phrase;
                    }
                }
            }
        }
    }
}
