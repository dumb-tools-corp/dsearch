module domain

import math

pub const fuzzy_threshold = 0.78

pub fn round2(v f64) f64 {
	return math.round(v * 100.0) / 100.0
}

pub fn round3(v f64) f64 {
	return math.round(v * 1000.0) / 1000.0
}

pub fn collapse_whitespace(s string) string {
	return s.fields().join(' ')
}

pub fn take_runes(s string, max_n int) string {
	runes := s.runes()
	return if runes.len <= max_n { s } else { runes[..max_n].string() }
}

// Truncate to at most `max_bytes` without splitting a multi-byte UTF-8 sequence.
pub fn utf8_truncate_bytes(s string, max_bytes int) string {
	if max_bytes <= 0 {
		return ''
	}
	if s.len <= max_bytes {
		return s
	}
	mut p := max_bytes
	for p > 0 && (s[p] & 0xc0) == 0x80 {
		p--
	}
	return s[..p]
}

pub fn compute_lexical_breakdown(bm25_raw f64, fts_matched bool, fts_is_and bool, total_slots f64, coverage f64, filename_bonus f64) ScoreBreakdown {
	cov_mult := coverage * coverage
	bm25_points := if fts_matched && bm25_raw > 0.0 {
		600.0 * bm25_raw / (bm25_raw + 12.0)
	} else {
		0.0
	}
	and_bonus := if fts_matched && fts_is_and && total_slots > 1.0 { 250.0 } else { 0.0 }
	total := (bm25_points + and_bonus) * cov_mult + filename_bonus
	mut channels := []string{}
	if fts_matched {
		channels << 'bm25'
	}
	if filename_bonus > 0.0 {
		channels << 'filename'
	}
	return ScoreBreakdown{
		bm25_raw:            round2(bm25_raw)
		bm25_points:         round2(bm25_points)
		and_bonus:           round2(and_bonus)
		coverage:            round2(coverage)
		coverage_multiplier: round3(cov_mult)
		filename_bonus:      round2(filename_bonus)
		final_score:         round2(total)
		channels:            channels
	}
}

pub fn apply_phrase_bonus(mut b ScoreBreakdown, bonus f64) {
	b.phrase_bonus = round2(b.phrase_bonus + bonus)
	b.final_score = round2(b.final_score + bonus)
}

pub fn format_score_explanation(b &ScoreBreakdown) string {
	mut parts := [
		'score=${b.final_score:.2f}',
		'bm25=${b.bm25_raw:.2f}(${b.bm25_points:.1f}pt)',
		'cov=${b.coverage:.2f}',
	]
	if b.filename_bonus > 0.0 {
		parts << 'fname=${b.filename_bonus:.1f}'
	}
	if b.phrase_bonus > 0.0 {
		parts << 'phrase=+${b.phrase_bonus:.1f}'
	}
	if b.dense_vector_sim > 0.0 {
		parts << 'vec=${b.dense_vector_sim:.3f}'
	}
	if b.rrf_score > 0.0 {
		parts << 'rrf=${b.rrf_score:.4f}'
	}
	if b.channels.len > 0 {
		parts << 'channels=${b.channels.join('+')}'
	}
	return parts.join(' ')
}

pub fn similarity_ratio(a string, b string) f64 {
	ar, br := a.runes(), b.runes()
	total := ar.len + br.len
	if total == 0 {
		return 1.0
	}
	if ar.len == 0 || br.len == 0 {
		return 0.0
	}
	mut dp := []int{len: br.len + 1}
	for ca in ar {
		mut prev := 0
		for j, cb in br {
			temp := dp[j + 1]
			if ca == cb {
				dp[j + 1] = prev + 1
			} else if dp[j] > dp[j + 1] {
				dp[j + 1] = dp[j]
			}
			prev = temp
		}
	}
	return (2.0 * f64(dp[br.len])) / f64(total)
}

pub fn fuzzy_token_similarity(query_tok string, candidate_word string) f64 {
	if query_tok == candidate_word {
		return 1.0
	}
	q_len, c_len := query_tok.runes().len, candidate_word.runes().len
	diff := if q_len > c_len { q_len - c_len } else { c_len - q_len }
	if q_len < 4 || c_len < 4 || diff > 3 {
		return 0.0
	}
	min_len := if q_len < c_len { q_len } else { c_len }
	if (2.0 * f64(min_len)) / f64(q_len + c_len) < fuzzy_threshold {
		return 0.0
	}
	return similarity_ratio(query_tok, candidate_word)
}

pub fn inspect_passage_and_phrase(title string, body string, raw_query_norm string, q_tokens []string, existing_snippet string) (bool, string) {
	body_cap := utf8_truncate_bytes(body, 32_768)
	can_phrase := raw_query_norm.len >= 6
	if existing_snippet.len > 0 {
		if !can_phrase {
			return false, existing_snippet
		}
		low_body := body_cap.to_lower()
		if !title.to_lower().contains(raw_query_norm) && !low_body.contains(raw_query_norm)
			&& (!raw_query_norm.contains(' ') || !collapse_whitespace(low_body).contains(raw_query_norm)) {
			return false, existing_snippet
		}
	}

	collapsed_orig := collapse_whitespace('${title}\n${body_cap}')
	norm_hay := collapsed_orig.to_lower()
	if can_phrase {
		if idx := norm_hay.index(raw_query_norm) {
			char_idx := norm_hay[..idx].runes().len
			chars := collapsed_orig.runes()
			start := if char_idx > 24 { char_idx - 24 } else { 0 }
			end := math.min(char_idx + raw_query_norm.runes().len + 56, chars.len)
			mut snip := chars[start..end].string().trim_space()
			if start > 0 {
				snip = '…${snip}'
			}
			if end < chars.len {
				snip = '${snip}…'
			}
			return true, snip
		}
	}
	if existing_snippet.len > 0 {
		return false, existing_snippet
	}

	// Find best matching line by token count (fast byte/substring check).
	mut best_line := ''
	mut best_hits := 0
	for line in body_cap.split_into_lines() {
		clean := collapse_whitespace(line)
		if clean.len < 4 {
			continue
		}
		low := clean.to_lower()
		mut hits := 0
		for t in q_tokens {
			if low.contains(t) {
				hits++
			}
		}
		if hits > best_hits {
			best_hits = hits
			best_line = take_runes(clean, 140)
		}
	}
	if best_line.len == 0 {
		for line in body_cap.split_into_lines() {
			clean := collapse_whitespace(line)
			if clean.len >= 8 {
				best_line = take_runes(clean, 140)
				break
			}
		}
	}
	return false, best_line
}

pub fn locate_match_line(body string, raw_query_norm string, q_tokens []string) int {
	src := utf8_truncate_bytes(body, 32_768)
	mut best_hits, mut best_line := 0, 0
	for idx, line in src.split_into_lines() {
		if line.len == 0 {
			continue
		}
		low := line.to_lower()
		if raw_query_norm.len > 0 && low.contains(raw_query_norm) {
			return idx + 1
		}
		mut hits := 0
		for t in q_tokens {
			if low.contains(t) {
				hits++
			}
		}
		if hits > best_hits {
			best_hits, best_line = hits, idx + 1
		}
	}
	return best_line
}

pub fn score_filename_match(path string, name string, q_lower string, q_tokens []string) f64 {
	name_lower := name.to_lower()
	if name_lower == q_lower {
		return 950.0
	}
	if name_lower.starts_with(q_lower) {
		return 720.0
	}
	if name_lower.contains(q_lower) {
		return 540.0
	}
	if q_tokens.len > 0 {
		if q_tokens.all(name_lower.contains(it)) {
			return 420.0
		}
		path_lower := path.to_lower()
		if q_tokens.all(path_lower.contains(it)) {
			return 260.0
		}
	}
	return 0.0
}
