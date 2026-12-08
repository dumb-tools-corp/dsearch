use super::SqliteIndexRepository;
use crate::adapters::fs::text_extract::{
    is_note_document_path, is_office_document_path, is_plain_text_path, render_document_preview,
};
use crate::domain::document::{is_image_extension, SearchHit};
use crate::domain::search::ranker::{
    apply_phrase_bonus, best_pdf_page, collapse_whitespace, compute_lexical_breakdown,
    fuzzy_token_similarity, fuzzy_token_threshold, inspect_passage_and_phrase, locate_match_line,
    round2, round3, score_filename_match, similarity_ratio, ScoreBreakdown,
};
use crate::domain::search::tokenizer::{extract_raw_tokens, tokenize_content};
use crate::error::Result;
use rusqlite::{params, Connection, OptionalExtension};
use std::collections::{HashMap, HashSet};
use std::path::Path;

impl SqliteIndexRepository {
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
                    COALESCE(substr(files_fts.body, 1, 320), '')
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
            let snippet = {
                let clean = collapse_whitespace(&snippet);
                let mut out: String = clean.chars().take(160).collect();
                if clean.chars().count() > 160 {
                    out.push('…');
                }
                out
            };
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
        let trigram_hits = search_trigram_pages(&conn, &unique_toks, limit, &mut matched_slots);

        let total_slots = unique_toks.len().max(1) as f64;
        let mut candidates: HashSet<String> = HashSet::new();
        candidates.extend(cos_scores.keys().cloned());
        candidates.extend(fts_hits.keys().cloned());
        candidates.extend(trigram_hits.keys().cloned());
        if mode != "content" {
            candidates.extend(fname_scores.keys().cloned());
        }

        let mut scored: Vec<SearchHit> = Vec::new();
        for path in candidates {
            let cos_sim = *cos_scores.get(&path).unwrap_or(&0.0);
            let fts_data = fts_hits.get(&path);
            let trigram_data = trigram_hits.get(&path);
            let f_bonus = if mode == "content" {
                0.0
            } else {
                *fname_scores.get(&path).unwrap_or(&0.0)
            };

            if cos_sim < 0.04 && fts_data.is_none() && trigram_data.is_none() && f_bonus <= 0.0 {
                continue;
            }

            let mut n_matched = matched_slots.get(&path).map(|s| s.len()).unwrap_or(0);
            if n_matched == 0 && (fts_data.is_some() || trigram_data.is_some() || f_bonus > 0.0) {
                n_matched = 1;
            }

            let coverage = (n_matched as f64 / total_slots).min(1.0);
            let (bm25_raw, fts_matched, fts_is_and, used_trigram_only) =
                if let Some((b, _, a)) = fts_data {
                    (*b, true, *a, false)
                } else if let Some((t_score, _)) = trigram_data {
                    (*t_score, true, false, true)
                } else {
                    (0.0, false, false, false)
                };
            let mut breakdown = compute_lexical_breakdown(
                cos_sim,
                bm25_raw,
                fts_matched,
                fts_is_and,
                total_slots,
                coverage,
                f_bonus,
            );
            if used_trigram_only {
                for ch in &mut breakdown.channels {
                    if ch == "bm25" {
                        *ch = "trigram".into();
                    }
                }
            } else if trigram_data.is_some() && !breakdown.channels.iter().any(|c| c == "trigram") {
                breakdown.channels.push("trigram".into());
            }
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
            } else if cos_sim >= 0.04 || fts_data.is_some() || trigram_data.is_some() {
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
                snippet: fts_data
                    .map(|(_, s, _)| s.clone())
                    .or_else(|| trigram_data.map(|(_, s)| s.clone()))
                    .unwrap_or_default(),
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
        // candidate document considered during ranking.
        let cache_dir = self.db_path.parent().unwrap_or_else(|| Path::new("."));
        for item in &mut scored {
            if item.preview.is_empty() {
                let p = Path::new(&item.path);
                let is_note = is_note_document_path(p);
                let is_office = is_office_document_path(p);
                if item.page.is_some() || is_note || is_office {
                    if let Some(preview) =
                        render_document_preview(p, item.page, cache_dir, "scrvn2write")
                    {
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

/// Typo-tolerant trigram search over OCR'd PDF and handwritten note pages
/// (`pdf_pages_trigram`). Finds words with OCR character slips (e.g. `"Entopy"`
/// for `"entropy"`, `"polor"` for `"polar"`, `"Integrelk"` for `"integral"`)
/// without requiring any extra RAM.
fn search_trigram_pages(
    conn: &Connection,
    unique_toks: &[String],
    limit: usize,
    matched_slots: &mut HashMap<String, HashSet<String>>,
) -> HashMap<String, (f64, String)> {
    let mut best_per_path_tok: HashMap<String, HashMap<String, (f64, String)>> = HashMap::new();
    let max_rows = (limit * 6).clamp(30, 120) as i64;

    for tok in unique_toks.iter().take(8) {
        let chars: Vec<char> = tok.chars().collect();
        if chars.len() < 4 {
            continue;
        }
        let mut seen_grams = HashSet::new();
        let mut grams: Vec<String> = Vec::new();
        for win in chars.windows(3) {
            if win.iter().all(|c| c.is_alphanumeric()) {
                let g: String = win.iter().collect();
                if seen_grams.insert(g.clone()) {
                    grams.push(format!("\"{g}\""));
                    if grams.len() >= 8 {
                        break;
                    }
                }
            }
        }
        if grams.is_empty() {
            continue;
        }
        let fts_q = grams.join(" OR ");
        let thresh = fuzzy_token_threshold(tok);
        let Ok(mut stmt) = conn.prepare(
            "SELECT path, body
             FROM pdf_pages_trigram
             WHERE pdf_pages_trigram MATCH ?1
             ORDER BY bm25(pdf_pages_trigram)
             LIMIT ?2",
        ) else {
            continue;
        };
        let Ok(rows) = stmt.query_map(params![fts_q, max_rows], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        }) else {
            continue;
        };
        for row in rows.flatten() {
            let (path, body) = row;
            let mut best_sim = 0.0_f64;
            let mut best_line = String::new();
            for line in body.lines() {
                let clean = collapse_whitespace(line);
                if clean.chars().count() < 4 {
                    continue;
                }
                let line_sim = extract_raw_tokens(&clean)
                    .iter()
                    .map(|w| fuzzy_token_similarity(tok, w))
                    .fold(0.0_f64, f64::max);
                if line_sim > best_sim {
                    best_sim = line_sim;
                    best_line = clean.chars().take(120).collect();
                }
            }
            if best_sim >= thresh {
                matched_slots
                    .entry(path.clone())
                    .or_default()
                    .insert(tok.clone());
                let tok_map = best_per_path_tok.entry(path).or_default();
                let should_update = tok_map
                    .get(tok)
                    .map(|(prev, _)| best_sim > *prev)
                    .unwrap_or(true);
                if should_update {
                    tok_map.insert(tok.clone(), (best_sim, best_line));
                }
            }
        }
    }

    let mut out = HashMap::new();
    for (path, tok_map) in best_per_path_tok {
        let mut total_score = 0.0_f64;
        let mut snippet = String::new();
        for (sim, line) in tok_map.into_values() {
            total_score += sim * 3.5;
            if snippet.is_empty() && !line.is_empty() {
                snippet = line;
            }
        }
        if total_score > 0.0 {
            out.insert(path, (total_score, snippet));
        }
    }
    out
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

        let item_path = Path::new(&item.path);
        if item.path.to_ascii_lowercase().ends_with(".pdf") || is_note_document_path(item_path) {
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::domain::document::FileEntry;
    use crate::ports::repository::IndexRepository;
    use std::path::PathBuf;

    #[test]
    fn trigram_search_matches_messy_handwriting_ocr_typos() {
        let dir = std::env::temp_dir().join(format!("dsearch-trigram-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let db = dir.join("index.db");
        let repo = SqliteIndexRepository::open(&db).unwrap();

        let note_path = dir.join("lecture_notes.scrvn");
        let note_str = note_path.to_string_lossy().to_string();
        let body = "Thermodynamics: Entopy increases in isolated systems.\nDouble Integrelk in polor coordinates.";
        let entry = FileEntry {
            path: PathBuf::from(&note_str),
            is_dir: false,
            mtime: 100,
            size: 1024,
            dev: 1,
            ino: 42,
        };
        repo.upsert_document(&entry, "lecture_notes.scrvn", body, true, &[])
            .unwrap();
        repo.replace_pdf_pages(
            &note_str,
            &[
                (
                    1,
                    "Thermodynamics: Entopy increases in isolated systems.".into(),
                    String::new(),
                ),
                (
                    2,
                    "Double Integrelk in polor coordinates.".into(),
                    String::new(),
                ),
            ],
            "hash-1",
        )
        .unwrap();
        repo.rebuild_sparse_index_if_needed(true).unwrap();

        let hits = repo.search("entropy", 10, "content").unwrap();
        assert_eq!(hits.len(), 1, "expected trigram match for 'Entopy'");
        assert_eq!(hits[0].path, note_str);
        assert_eq!(hits[0].page, Some(1));
        assert!(
            hits[0]
                .explain
                .as_ref()
                .map(|e| e.channels.iter().any(|c| c == "trigram"))
                .unwrap_or(false),
            "expected trigram channel in breakdown: {:?}",
            hits[0].explain
        );

        let hits2 = repo.search("polar integral", 10, "content").unwrap();
        assert_eq!(
            hits2.len(),
            1,
            "expected trigram match for 'polor Integrelk'"
        );
        assert_eq!(hits2[0].page, Some(2));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
