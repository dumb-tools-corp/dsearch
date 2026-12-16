module store

import db.sqlite
import math
import domain
import fs

fn format_fts_term(tok string) string {
	lemma := domain.lemmatize_token(tok)
	base := if tok.runes().len >= 4 { '"${tok}"*' } else { '"${tok}"' }
	if lemma != tok {
		lterm := if lemma.runes().len >= 4 { '"${lemma}"*' } else { '"${lemma}"' }
		return '(${base} OR ${lterm})'
	}
	return base
}

fn dedup_tokens(toks []string) []string {
	mut seen := map[string]bool{}
	mut out := []string{cap: toks.len}
	for t in toks {
		if !seen[t] {
			seen[t] = true
			out << t
		}
	}
	return out
}

fn select_fts_tokens(unique_toks []string, max_tokens int) []string {
	if unique_toks.len <= max_tokens {
		return unique_toks.clone()
	}
	mut idxs := []int{len: unique_toks.len, init: index}
	idxs.sort_with_compare(fn [unique_toks] (a &int, b &int) int {
		la, lb := unique_toks[*a].runes().len, unique_toks[*b].runes().len
		if la != lb {
			return if la > lb { -1 } else { 1 }
		}
		return if *a < *b { -1 } else { 1 }
	})
	mut top := idxs[..max_tokens].clone()
	top.sort()
	return top.map(unique_toks[it])
}

fn run_fts_tiers(db &sqlite.DB, queries []string, is_and_flags []bool, selected_toks []string, limit int, mut fts_hits map[string]FtsHit, mut matched_slots map[string]map[string]bool) {
	fts_lim := (limit * 2).str()
	page_lim := (limit * 3).str()
	for qi, fq in queries {
		is_and := is_and_flags[qi]
		if !is_and && ((selected_toks.len >= 3 && fts_hits.len >= 1) || fts_hits.len >= 2) {
			break
		}
		for row in db.exec_param_many('SELECT path, bm25(files_fts, 0.0, 10.0, 1.0) AS rank
			FROM files_fts WHERE files_fts MATCH ?1 ORDER BY rank LIMIT CAST(?2 AS INTEGER)',
			[fq, fts_lim]) or { [] } {
			p := row.vals[0]
			bm25 := math.max(-row.vals[1].f64(), 0.0)
			if prev := fts_hits[p] {
				if !((is_and && !prev.is_and) || (is_and == prev.is_and && bm25 > prev.bm25)) {
					continue
				}
			}
			fts_hits[p] = FtsHit{
				bm25:   bm25
				is_and: is_and
			}
			if is_and {
				mark_slots(p, selected_toks, mut matched_slots)
			}
		}
		for row in db.exec_param_many('SELECT path, page_no, bm25(pdf_pages_fts) AS rank
			FROM pdf_pages_fts WHERE pdf_pages_fts MATCH ?1 ORDER BY rank LIMIT CAST(?2 AS INTEGER)',
			[fq, page_lim]) or { [] } {
			p := row.vals[0]
			bm25 := math.max(-row.vals[2].f64(), 0.0)
			if prev := fts_hits[p] {
				if !((is_and && !prev.is_and) || (is_and == prev.is_and && bm25 > prev.bm25)) {
					continue
				}
			}
			fts_hits[p] = FtsHit{
				bm25:    bm25
				page_no: row.vals[1].int()
				is_and:  is_and
			}
			if is_and {
				mark_slots(p, selected_toks, mut matched_slots)
			}
		}
	}
}

fn mark_slots(path string, toks []string, mut matched_slots map[string]map[string]bool) {
	if path !in matched_slots {
		matched_slots[path] = map[string]bool{}
	}
	for t in toks {
		matched_slots[path][t] = true
	}
}

fn search_trigram_pages(db &sqlite.DB, unique_toks []string, limit int, mut matched_slots map[string]map[string]bool) map[string]FtsHit {
	mut best := map[string]FtsHit{}
	max_rows := if limit * 4 < 24 { 24 } else if limit * 4 > 80 { 80 } else { limit * 4 }
	max_t := if unique_toks.len < 6 { unique_toks.len } else { 6 }
	for tok in unique_toks[..max_t] {
		runes := tok.runes()
		if runes.len < 4 {
			continue
		}
		mut seen_g := map[string]bool{}
		mut grams := []string{}
		for i := 0; i + 3 <= runes.len && grams.len < 8; i++ {
			g := runes[i..i + 3].string()
			if !seen_g[g] {
				seen_g[g] = true
				grams << '"${g}"'
			}
		}
		rows := db.exec_param_many('SELECT p.path, p.page_no, p.body
			FROM pdf_pages_trigram t
			JOIN pdf_pages p ON p.id = t.rowid
			WHERE pdf_pages_trigram MATCH ?1 LIMIT CAST(?2 AS INTEGER)',
			[grams.join(' OR '), max_rows.str()]) or { continue }
		for row in rows {
			p, page_no := row.vals[0], row.vals[1].int()
			mut best_sim, mut best_line := 0.0, ''
			for line in row.vals[2].split_into_lines() {
				clean := domain.collapse_whitespace(line)
				if clean.runes().len < 4 {
					continue
				}
				mut line_sim := 0.0
				for w in domain.extract_raw_tokens(clean) {
					line_sim = math.max(line_sim, domain.fuzzy_token_similarity(tok, w))
				}
				if line_sim > best_sim {
					best_sim, best_line = line_sim, domain.take_runes(clean, 120)
				}
			}
			if best_sim >= domain.fuzzy_threshold {
				mark_slots(p, [tok], mut matched_slots)
				sc := best_sim * 3.5
				if prev := best[p] {
					if sc <= prev.bm25 {
						continue
					}
				}
				best[p] = FtsHit{
					bm25:    sc
					snippet: best_line
					page_no: page_no
					is_tri:  true
				}
			}
		}
	}
	return best
}

fn enrich_top_hits(db sqlite.DB, mut scored []domain.SearchHit, raw_query_norm string, q_tokens []string) {
	mut non_paged := []string{}
	for item in scored {
		if item.page == 0 && !item.path.to_lower().ends_with('.pdf')
			&& !item.path.to_lower().ends_with('.zim') && !fs.is_note_document_path(item.path) {
			non_paged << item.path
		}
	}
	mut fts_titles := map[string]string{}
	mut fts_bodies := map[string]string{}
	if non_paged.len > 0 {
		for row in sql db {
			select from FileFtsRow where path in non_paged
		} or { []FileFtsRow{} } {
			fts_titles[row.path] = row.title
			fts_bodies[row.path] = row.body
		}
	}

	for mut item in scored {
		if item.page > 0 {
			p, pg_no := item.path, item.page
			rows := sql db {
				select body, preview_path from PdfPageRow where path == p && page_no == pg_no limit 1
			} or { continue }
			if rows.len > 0 {
				if rows[0].preview_path.len > 0 {
					item.preview = rows[0].preview_path
				}
				ph, snip := domain.inspect_passage_and_phrase('', rows[0].body, raw_query_norm, q_tokens, item.snippet)
				if snip.len > 0 {
					item.snippet = snip
				}
				if ph && !item.phrase {
					item.phrase = true
					item.score = domain.round2(item.score + 750.0)
					if item.has_explain {
						domain.apply_phrase_bonus(mut item.explain, 750.0)
					}
				}
			}
			continue
		}
		if body := fts_bodies[item.path] {
			ph, snip := domain.inspect_passage_and_phrase(fts_titles[item.path], body, raw_query_norm, q_tokens, item.snippet)
			item.phrase, item.snippet = ph, snip
			if ph {
				item.score = domain.round2(item.score + 750.0)
				if item.has_explain {
					domain.apply_phrase_bonus(mut item.explain, 750.0)
				}
			}
			if fs.is_plain_text_path(item.path) {
				item.line = domain.locate_match_line(body, raw_query_norm, q_tokens)
			}
		}
	}
}
