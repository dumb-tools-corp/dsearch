module domain

import math

pub struct PageCandidate {
pub mut:
	page_no int
	body    string
	preview string
}

pub fn round2(v f64) f64 {
	return math.round(v * 100.0) / 100.0
}

pub fn round3(v f64) f64 {
	return math.round(v * 1000.0) / 1000.0
}

pub fn compute_lexical_breakdown(cos_sim f64, bm25_raw f64, fts_matched bool, fts_is_and bool, total_slots f64, coverage f64, filename_bonus f64) ScoreBreakdown {
	cov_mult := coverage * coverage
	tfidf_points := (if cos_sim > 0.0 { cos_sim } else { 0.0 }) * 1200.0
	bm25_points := if fts_matched && bm25_raw > 0.0 {
		600.0 * bm25_raw / (bm25_raw + 12.0)
	} else {
		0.0
	}
	and_bonus := if fts_matched && fts_is_and && total_slots > 1.0 { 250.0 } else { 0.0 }
	total := (tfidf_points + bm25_points + and_bonus) * cov_mult + filename_bonus

	mut channels := []string{}
	if cos_sim >= 0.04 {
		channels << 'tfidf'
	}
	if fts_matched {
		channels << 'bm25'
	}
	if filename_bonus > 0.0 {
		channels << 'filename'
	}

	return ScoreBreakdown{
		tfidf_cosine: round3(cos_sim)
		tfidf_points: round2(tfidf_points)
		bm25_raw: round2(bm25_raw)
		bm25_points: round2(bm25_points)
		and_bonus: round2(and_bonus)
		coverage: round2(coverage)
		coverage_multiplier: round3(cov_mult)
		filename_bonus: round2(filename_bonus)
		final_score: round2(total)
		channels: channels
	}
}

pub fn apply_phrase_bonus(mut b ScoreBreakdown, bonus f64) {
	b.phrase_bonus = round2(b.phrase_bonus + bonus)
	b.final_score = round2(b.final_score + bonus)
}

pub fn format_score_explanation(b &ScoreBreakdown) string {
	mut parts := [
		'score=${b.final_score:.2f}',
		'tfidf=${b.tfidf_cosine:.3f}(${b.tfidf_points:.1f}pt)',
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

pub fn fuzzy_token_threshold(_ string) f64 {
	return 0.78
}

// Zero-allocation stack DP for ASCII tokens up to 63 bytes.
pub fn similarity_ratio(a string, b string) f64 {
	if a.is_ascii() && b.is_ascii() && b.len < 64 {
		total := a.len + b.len
		if total == 0 {
			return 1.0
		}
		if a.len == 0 || b.len == 0 {
			return 0.0
		}
		mut dp := [64]u16{}
		for i := 0; i < a.len; i++ {
			ca := a[i]
			mut prev := u16(0)
			for j := 0; j < b.len; j++ {
				temp := dp[j + 1]
				if ca == b[j] {
					dp[j + 1] = prev + 1
				} else if dp[j] > dp[j + 1] {
					dp[j + 1] = dp[j]
				}
				prev = temp
			}
		}
		return (2.0 * f64(dp[b.len])) / f64(total)
	}
	a_runes := a.runes()
	b_runes := b.runes()
	total := a_runes.len + b_runes.len
	if total == 0 {
		return 1.0
	}
	if a_runes.len == 0 || b_runes.len == 0 {
		return 0.0
	}
	mut dp := []int{len: b_runes.len + 1}
	for ca in a_runes {
		mut prev := 0
		for j, cb in b_runes {
			temp := dp[j + 1]
			if ca == cb {
				dp[j + 1] = prev + 1
			} else if dp[j] > dp[j + 1] {
				dp[j + 1] = dp[j]
			}
			prev = temp
		}
	}
	return (2.0 * f64(dp[b_runes.len])) / f64(total)
}

pub fn fuzzy_token_similarity(query_tok string, candidate_word string) f64 {
	if query_tok == candidate_word {
		return 1.0
	}
	q_len := query_tok.runes().len
	c_len := candidate_word.runes().len
	diff := if q_len > c_len { q_len - c_len } else { c_len - q_len }
	if q_len < 4 || c_len < 4 || diff > 3 {
		return 0.0
	}
	min_len := if q_len < c_len { q_len } else { c_len }
	if (2.0 * f64(min_len)) / f64(q_len + c_len) < fuzzy_token_threshold(query_tok) {
		return 0.0
	}
	return similarity_ratio(query_tok, candidate_word)
}

pub fn collapse_whitespace(s string) string {
	return s.fields().join(' ')
}

pub fn take_runes(s string, max_n int) string {
	runes := s.runes()
	if runes.len <= max_n {
		return s
	}
	return runes[..max_n].string()
}

pub fn inspect_passage_and_phrase(title string, body string, raw_query_norm string, q_tokens []string, existing_snippet string) (bool, string) {
	body_slice := take_runes(body, 250_000)
	hay := '${title}\n${body_slice}'
	collapsed_orig := collapse_whitespace(hay)
	norm_hay := collapsed_orig.to_lower()

	phrase_hit := raw_query_norm.runes().len >= 6 && norm_hay.contains(raw_query_norm)
	if existing_snippet.len > 0 && !phrase_hit {
		return false, existing_snippet
	}
	if phrase_hit {
		if idx := norm_hay.index(raw_query_norm) {
			char_idx := norm_hay[..idx].runes().len
			q_len := raw_query_norm.runes().len
			chars := collapsed_orig.runes()
			start := if char_idx > 24 { char_idx - 24 } else { 0 }
			end_raw := char_idx + q_len + 56
			end := if end_raw < chars.len { end_raw } else { chars.len }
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

	mut tok_set := map[string]bool{}
	for t in q_tokens {
		tok_set[t] = true
	}
	mut best_line := existing_snippet
	mut best_hits := 0

	body_lines_src := take_runes(body, 100_000)
	for line in body_lines_src.split_into_lines() {
		clean := collapse_whitespace(line)
		if clean.runes().len < 4 {
			continue
		}
		mut matched := map[string]bool{}
		for t in extract_raw_tokens(clean) {
			if tok_set[t] {
				matched[t] = true
			}
		}
		if matched.len > best_hits {
			best_hits = matched.len
			best_line = take_runes(clean, 120)
		}
	}

	if best_hits == 0 {
		mut best_fuzzy := 0.0
		for line in body_lines_src.split_into_lines() {
			clean := collapse_whitespace(line)
			if clean.runes().len < 4 {
				continue
			}
			line_toks := extract_raw_tokens(clean)
			mut score := 0.0
			for qt in q_tokens {
				if qt.runes().len < 4 {
					continue
				}
				thresh := fuzzy_token_threshold(qt)
				mut max_sim := 0.0
				for lt in line_toks {
					s := fuzzy_token_similarity(qt, lt)
					if s > max_sim {
						max_sim = s
					}
				}
				if max_sim >= thresh {
					score += max_sim
				}
			}
			if score > best_fuzzy {
				best_fuzzy = score
				best_line = take_runes(clean, 120)
			}
		}
	}

	if best_hits == 0 && best_line.len == 0 {
		short_src := take_runes(body, 4_000)
		for line in short_src.split_into_lines() {
			clean := collapse_whitespace(line)
			if clean.runes().len >= 8 {
				best_line = take_runes(clean, 120)
				break
			}
		}
	}

	return phrase_hit, best_line
}

pub fn locate_match_line(body string, raw_query_norm string, q_tokens []string) int {
	mut tok_set := map[string]bool{}
	for t in q_tokens {
		tok_set[t] = true
	}
	mut best_hits := 0
	mut best_line := 0
	for idx, line in body.split_into_lines() {
		clean := collapse_whitespace(line).to_lower()
		if clean.len == 0 {
			continue
		}
		if raw_query_norm.len > 0 && clean.contains(raw_query_norm) {
			return idx + 1
		}
		mut matched := map[string]bool{}
		for t in extract_raw_tokens(clean) {
			if tok_set[t] {
				matched[t] = true
			}
		}
		if matched.len > best_hits {
			best_hits = matched.len
			best_line = idx + 1
		}
	}
	return best_line
}

pub fn best_pdf_page(pages []PageCandidate, raw_query_norm string, q_tokens []string) int {
	mut tok_set := map[string]bool{}
	for t in q_tokens {
		tok_set[t] = true
	}
	mut best_score := 0
	mut best_idx := -1
	for i, page in pages {
		norm := collapse_whitespace(page.body).to_lower()
		if raw_query_norm.len > 0 && norm.contains(raw_query_norm) {
			return i
		}
		page_toks := extract_raw_tokens(norm)
		mut page_set := map[string]bool{}
		for pt in page_toks {
			page_set[pt] = true
		}
		mut exact_hits := 0
		for pt, _ in page_set {
			if tok_set[pt] {
				exact_hits++
			}
		}
		mut fuzzy_pts := 0
		if exact_hits == 0 {
			for qt, _ in tok_set {
				if qt.runes().len < 4 {
					continue
				}
				thresh := fuzzy_token_threshold(qt)
				mut max_sim := 0.0
				for pt, _ in page_set {
					s := fuzzy_token_similarity(qt, pt)
					if s > max_sim {
						max_sim = s
					}
				}
				if max_sim >= thresh {
					fuzzy_pts += int(math.round(max_sim * 60.0))
				}
			}
		}
		score := exact_hits * 100 + fuzzy_pts
		if score > best_score {
			best_score = score
			best_idx = i
		}
	}
	return best_idx
}

pub fn score_filename_match(path string, name string, q_lower string, q_tokens []string) f64 {
	name_lower := name.to_lower()
	path_lower := path.to_lower()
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
		mut all_name := true
		for t in q_tokens {
			if !name_lower.contains(t) {
				all_name = false
				break
			}
		}
		if all_name {
			return 420.0
		}
		mut all_path := true
		for t in q_tokens {
			if !path_lower.contains(t) {
				all_path = false
				break
			}
		}
		if all_path {
			return 260.0
		}
	}
	return 0.0
}
