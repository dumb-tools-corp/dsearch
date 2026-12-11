use crate::domain::search::tokenizer::extract_raw_tokens;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ScoreBreakdown {
    /// Sparse TF-IDF cosine similarity (0..=1).
    pub tfidf_cosine: f64,
    /// Weighted TF-IDF points before coverage scaling.
    pub tfidf_points: f64,
    /// Raw positive FTS5 BM25 score.
    pub bm25_raw: f64,
    /// Weighted BM25 points before coverage scaling.
    pub bm25_points: f64,
    /// Bonus awarded when all query tokens match via FTS5 AND.
    pub and_bonus: f64,
    /// Fraction of unique query tokens matched (0..=1).
    pub coverage: f64,
    /// Quadratic coverage multiplier (`coverage^2`).
    pub coverage_multiplier: f64,
    /// Direct filename/path match bonus.
    pub filename_bonus: f64,
    /// Exact contiguous phrase match bonus.
    pub phrase_bonus: f64,
    /// Dense vector cosine similarity (MiniLM / CLIP), when semantic retrieval ran.
    pub dense_vector_sim: f64,
    /// Reciprocal Rank Fusion score when multiple channels were fused.
    pub rrf_score: f64,
    /// Final combined ranking score.
    pub final_score: f64,
    /// Retrieval channels that contributed to this hit (e.g. `tfidf`, `bm25`, `filename`, `vector:text`, `vector:clip`).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub channels: Vec<String>,
}

pub fn round2(v: f64) -> f64 {
    (v * 100.0).round() / 100.0
}

pub fn round3(v: f64) -> f64 {
    (v * 1000.0).round() / 1000.0
}

/// Compute the lexical score breakdown combining sparse TF-IDF cosine, FTS5 BM25,
/// token coverage, and filename/path match bonus.
pub fn compute_lexical_breakdown(
    cos_sim: f64,
    bm25_raw: f64,
    fts_matched: bool,
    fts_is_and: bool,
    total_slots: f64,
    coverage: f64,
    filename_bonus: f64,
) -> ScoreBreakdown {
    let cov_mult = coverage * coverage;
    let tfidf_points = cos_sim.max(0.0) * 1200.0;
    let bm25_points = if fts_matched {
        (bm25_raw * 30.0).min(300.0)
    } else {
        0.0
    };
    let and_bonus = if fts_matched && fts_is_and && total_slots > 1.0 {
        250.0
    } else {
        0.0
    };
    let total = (tfidf_points + bm25_points + and_bonus) * cov_mult + filename_bonus;

    let mut channels = Vec::new();
    if cos_sim >= 0.04 {
        channels.push("tfidf".into());
    }
    if fts_matched {
        channels.push("bm25".into());
    }
    if filename_bonus > 0.0 {
        channels.push("filename".into());
    }

    ScoreBreakdown {
        tfidf_cosine: round3(cos_sim),
        tfidf_points: round2(tfidf_points),
        bm25_raw: round2(bm25_raw),
        bm25_points: round2(bm25_points),
        and_bonus: round2(and_bonus),
        coverage: round2(coverage),
        coverage_multiplier: round3(cov_mult),
        filename_bonus: round2(filename_bonus),
        phrase_bonus: 0.0,
        dense_vector_sim: 0.0,
        rrf_score: 0.0,
        final_score: round2(total),
        channels,
    }
}

pub fn apply_phrase_bonus(breakdown: &mut ScoreBreakdown, bonus: f64) {
    breakdown.phrase_bonus = round2(breakdown.phrase_bonus + bonus);
    breakdown.final_score = round2(breakdown.final_score + bonus);
}

pub fn format_score_explanation(b: &ScoreBreakdown) -> String {
    let mut parts = vec![
        format!("score={:.2}", b.final_score),
        format!("tfidf={:.3}({:.1}pt)", b.tfidf_cosine, b.tfidf_points),
        format!("bm25={:.2}({:.1}pt)", b.bm25_raw, b.bm25_points),
        format!("cov={:.2}", b.coverage),
    ];
    if b.filename_bonus > 0.0 {
        parts.push(format!("fname={:.1}", b.filename_bonus));
    }
    if b.phrase_bonus > 0.0 {
        parts.push(format!("phrase=+{:.1}", b.phrase_bonus));
    }
    if b.dense_vector_sim > 0.0 {
        parts.push(format!("vec={:.3}", b.dense_vector_sim));
    }
    if b.rrf_score > 0.0 {
        parts.push(format!("rrf={:.4}", b.rrf_score));
    }
    if !b.channels.is_empty() {
        parts.push(format!("channels={}", b.channels.join("+")));
    }
    parts.join(" ")
}

/// Similarity ratio matching Python's `difflib.SequenceMatcher(None, a, b).ratio()`.
pub fn similarity_ratio(a: &str, b: &str) -> f64 {
    let a_chars: Vec<char> = a.chars().collect();
    let b_chars: Vec<char> = b.chars().collect();
    let total = a_chars.len() + b_chars.len();
    if total == 0 {
        return 1.0;
    }
    if a_chars.is_empty() || b_chars.is_empty() {
        return 0.0;
    }

    let mut dp = vec![0usize; b_chars.len() + 1];
    for &ca in &a_chars {
        let mut prev = 0;
        for (j, &cb) in b_chars.iter().enumerate() {
            let temp = dp[j + 1];
            if ca == cb {
                dp[j + 1] = prev + 1;
            } else if dp[j] > dp[j + 1] {
                dp[j + 1] = dp[j];
            }
            prev = temp;
        }
    }
    let matches = dp[b_chars.len()];
    (2.0 * (matches as f64)) / (total as f64)
}

/// Fuzzy similarity threshold for typo-tolerant OCR token matching.
pub fn fuzzy_token_threshold(query_tok: &str) -> f64 {
    if query_tok.chars().count() >= 6 {
        0.68
    } else {
        0.72
    }
}

/// Similarity between a query token and a candidate document token, returning
/// `0.0` for tokens too short or differing too widely in length.
pub fn fuzzy_token_similarity(query_tok: &str, candidate_word: &str) -> f64 {
    if query_tok == candidate_word {
        return 1.0;
    }
    let q_len = query_tok.chars().count();
    let c_len = candidate_word.chars().count();
    if q_len < 4 || c_len < 4 || q_len.abs_diff(c_len) > 3 {
        return 0.0;
    }
    similarity_ratio(query_tok, candidate_word)
}

pub fn collapse_whitespace(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Check for contiguous phrase match and extract the highest-density passage snippet.
pub fn inspect_passage_and_phrase(
    title: &str,
    body: &str,
    raw_query_norm: &str,
    q_tokens: &[String],
    existing_snippet: &str,
) -> (bool, String) {
    let body_slice: String = body.chars().take(35_000).collect();
    let collapsed_body = collapse_whitespace(&body_slice);
    let norm_body = collapsed_body.to_ascii_lowercase();
    let norm_title = collapse_whitespace(title).to_ascii_lowercase();

    // The title is rendered separately by callers, so phrase detection may use
    // it but snippet extraction must stay inside the body. Otherwise a match at
    // the start of the body pulls the filename into every snippet.
    let phrase_hit = raw_query_norm.chars().count() >= 6
        && (norm_body.contains(raw_query_norm) || norm_title.contains(raw_query_norm));

    if !existing_snippet.is_empty() && !phrase_hit {
        return (false, existing_snippet.to_string());
    }

    if phrase_hit {
        if let Some(byte_idx) = norm_body.find(raw_query_norm) {
            let char_idx = norm_body[..byte_idx].chars().count();
            let q_len = raw_query_norm.chars().count();
            let chars: Vec<char> = collapsed_body.chars().collect();
            let start = char_idx.saturating_sub(24);
            let end = (char_idx + q_len + 56).min(chars.len());
            let mut snippet: String = chars[start..end].iter().collect();
            snippet = snippet.trim().to_string();
            if start > 0 {
                snippet = format!("…{snippet}");
            }
            if end < chars.len() {
                snippet.push('…');
            }
            return (true, snippet);
        }
        // Phrase only appears in the filename; keep the existing body snippet.
        if !existing_snippet.is_empty() {
            return (true, existing_snippet.to_string());
        }
    }

    let tok_set: HashSet<&str> = q_tokens.iter().map(|s| s.as_str()).collect();
    let mut best_line = existing_snippet.to_string();
    let mut best_hits = 0usize;

    let body_lines_src: String = body.chars().take(25_000).collect();
    for line in body_lines_src.lines() {
        let clean = collapse_whitespace(line);
        if clean.chars().count() < 4 {
            continue;
        }
        let line_toks = extract_raw_tokens(&clean);
        let hits = line_toks
            .iter()
            .filter(|t| tok_set.contains(t.as_str()))
            .collect::<HashSet<_>>()
            .len();
        if hits > best_hits {
            best_hits = hits;
            best_line = clean.chars().take(120).collect();
        }
    }

    if best_hits == 0 {
        let mut best_fuzzy = 0.0_f64;
        for line in body_lines_src.lines() {
            let clean = collapse_whitespace(line);
            if clean.chars().count() < 4 {
                continue;
            }
            let line_toks = extract_raw_tokens(&clean);
            let score: f64 = q_tokens
                .iter()
                .filter(|qt| qt.chars().count() >= 4)
                .map(|qt| {
                    let thresh = fuzzy_token_threshold(qt);
                    let sim = line_toks
                        .iter()
                        .map(|lt| fuzzy_token_similarity(qt, lt))
                        .fold(0.0_f64, f64::max);
                    if sim >= thresh {
                        sim
                    } else {
                        0.0
                    }
                })
                .sum();
            if score > best_fuzzy {
                best_fuzzy = score;
                best_line = clean.chars().take(120).collect();
            }
        }
    }

    if best_hits == 0 && best_line.is_empty() {
        let short_src: String = body.chars().take(4_000).collect();
        for line in short_src.lines() {
            let clean = collapse_whitespace(line);
            if clean.chars().count() >= 8 {
                best_line = clean.chars().take(120).collect();
                break;
            }
        }
    }

    (phrase_hit, best_line)
}

/// 1-based line of the best match in `body`: the first line containing the whole
/// phrase, otherwise the line with the most distinct query tokens.
pub fn locate_match_line(body: &str, raw_query_norm: &str, q_tokens: &[String]) -> Option<usize> {
    let tok_set: HashSet<&str> = q_tokens.iter().map(|s| s.as_str()).collect();
    let mut best: Option<(usize, usize)> = None; // (hits, line_no)
    for (idx, line) in body.lines().enumerate() {
        let clean = collapse_whitespace(line).to_ascii_lowercase();
        if clean.is_empty() {
            continue;
        }
        if !raw_query_norm.is_empty() && clean.contains(raw_query_norm) {
            return Some(idx + 1);
        }
        let hits = extract_raw_tokens(&clean)
            .iter()
            .filter(|t| tok_set.contains(t.as_str()))
            .collect::<HashSet<_>>()
            .len();
        if hits > best.map(|b| b.0).unwrap_or(0) {
            best = Some((hits, idx + 1));
        }
    }
    best.map(|(_, line)| line)
}

/// Index into `pages` of the page that best matches: pages containing the whole
/// phrase win, then pages with the most distinct exact query tokens, then fuzzy
/// token matches (for typo-tolerant handwriting OCR), preferring earlier pages on ties.
pub fn best_pdf_page(
    pages: &[(i64, String, String)],
    raw_query_norm: &str,
    q_tokens: &[String],
) -> Option<usize> {
    let tok_set: HashSet<&str> = q_tokens.iter().map(|s| s.as_str()).collect();
    let mut best: Option<(usize, usize)> = None; // (score, index)
    for (i, (_, body, _)) in pages.iter().enumerate() {
        let norm = collapse_whitespace(body).to_ascii_lowercase();
        let page_toks = extract_raw_tokens(&norm);
        let page_tok_set: HashSet<&str> = page_toks.iter().map(|s| s.as_str()).collect();
        let exact_hits = page_tok_set
            .iter()
            .filter(|t| tok_set.contains(**t))
            .count();
        let mut fuzzy_pts = 0usize;
        for qt in &tok_set {
            if page_tok_set.contains(qt) || qt.chars().count() < 4 {
                continue;
            }
            let thresh = fuzzy_token_threshold(qt);
            let max_sim = page_tok_set
                .iter()
                .map(|pt| fuzzy_token_similarity(qt, pt))
                .fold(0.0_f64, f64::max);
            if max_sim >= thresh {
                fuzzy_pts += (max_sim * 60.0).round() as usize;
            }
        }
        let phrase = !raw_query_norm.is_empty() && norm.contains(raw_query_norm);
        let score = if phrase { 10_000 } else { 0 } + exact_hits * 100 + fuzzy_pts;
        if score > best.map(|b| b.0).unwrap_or(0) {
            best = Some((score, i));
        }
    }
    best.map(|(_, i)| i)
}

/// Score filename/path relevance so `dsearch query` serves both direct file search and content search.
pub fn score_filename_match(path: &str, name: &str, q_lower: &str, q_tokens: &[String]) -> f64 {
    let name_lower = name.to_ascii_lowercase();
    let path_lower = path.to_ascii_lowercase();

    if name_lower == q_lower {
        return 950.0;
    }
    if name_lower.starts_with(q_lower) {
        return 720.0;
    }
    if name_lower.contains(q_lower) {
        return 540.0;
    }
    if !q_tokens.is_empty() && q_tokens.iter().all(|t| name_lower.contains(t)) {
        return 420.0;
    }
    if !q_tokens.is_empty() && q_tokens.iter().all(|t| path_lower.contains(t)) {
        return 260.0;
    }
    0.0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lexical_breakdown_tracks_tfidf_bm25_and_phrase_bonus() {
        let mut b = compute_lexical_breakdown(0.5, 4.0, true, true, 2.0, 1.0, 420.0);
        assert_eq!(b.tfidf_cosine, 0.5);
        assert_eq!(b.tfidf_points, 600.0);
        assert_eq!(b.bm25_raw, 4.0);
        assert_eq!(b.bm25_points, 120.0);
        assert_eq!(b.and_bonus, 250.0);
        assert_eq!(b.filename_bonus, 420.0);
        assert_eq!(b.final_score, 1390.0);
        assert_eq!(b.channels, vec!["tfidf", "bm25", "filename"]);

        apply_phrase_bonus(&mut b, 750.0);
        assert_eq!(b.phrase_bonus, 750.0);
        assert_eq!(b.final_score, 2140.0);

        let explained = format_score_explanation(&b);
        assert!(explained.contains("tfidf=0.500"));
        assert!(explained.contains("bm25=4.00"));
        assert!(explained.contains("phrase=+750.0"));
    }

    #[test]
    fn snippet_does_not_repeat_the_filename() {
        let (phrase_hit, snippet) = inspect_passage_and_phrase(
            "thermodynamics.md",
            "Entropy and the second law. Heat flows spontaneously from hot to cold.",
            "entropy",
            &["entropy".to_string()],
            "",
        );
        assert!(phrase_hit);
        assert!(
            !snippet.contains("thermodynamics.md"),
            "snippet leaked the filename: {snippet}"
        );
        assert!(snippet.contains("Entropy"), "snippet was: {snippet}");
    }

    #[test]
    fn title_only_match_does_not_leak_into_snippet() {
        let (phrase_hit, snippet) = inspect_passage_and_phrase(
            "kelsier.md",
            "A crew plans a heist against the empire.",
            "kelsier",
            &["kelsier".to_string()],
            "",
        );
        assert!(phrase_hit);
        assert!(
            !snippet.contains("kelsier.md"),
            "snippet leaked the filename: {snippet}"
        );
    }

    #[test]
    fn best_pdf_page_falls_back_to_fuzzy_handwriting_ocr_matches() {
        let pages = vec![
            (
                1,
                "Cover sheet for physics lecture".to_string(),
                String::new(),
            ),
            (
                2,
                "Definition of Entopy and spontaneous heat flow".to_string(),
                String::new(),
            ),
            (
                3,
                "Double Integrelk in polor coordinates".to_string(),
                String::new(),
            ),
        ];
        assert_eq!(
            best_pdf_page(&pages, "entropy", &["entropy".into()]),
            Some(1)
        );
        assert_eq!(
            best_pdf_page(
                &pages,
                "polar integral",
                &["polar".into(), "integral".into()]
            ),
            Some(2)
        );
    }
}
