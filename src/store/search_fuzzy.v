module store

import db.sqlite
import math
import domain
import fs

fn escape_like(s string) string {
	return s.replace('\\', '\\\\').replace('%', '\\%').replace('_', '\\_')
}

fn format_fts_term(tok string) string {
	esc := tok.replace('"', '""')
	lemma := domain.lemmatize_token(tok).replace('"', '""')
	base := if tok.runes().len >= 4 { '"${esc}"*' } else { '"${esc}"' }
	if lemma != esc {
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

fn sql_type_expr(t string, mut next_p &int, mut params []string) string {
	return match t {
		'image', 'img', 'images' {
			"(f.entry_kind = 'image' OR f.name_lower LIKE '%.png' OR f.name_lower LIKE '%.jpg' OR f.name_lower LIKE '%.jpeg' OR f.name_lower LIKE '%.webp' OR f.name_lower LIKE '%.gif' OR f.name_lower LIKE '%.bmp')"
		}
		'doc', 'docs', 'document' {
			"f.entry_kind = 'doc'"
		}
		'note', 'notes', 'handwriting' {
			"(f.entry_kind = 'note' OR f.name_lower LIKE '%.scrvn' OR f.name_lower LIKE '%.xopp' OR f.name_lower LIKE '%.rnote' OR f.name_lower LIKE '%.svgz' OR f.name_lower LIKE '%.excalidraw')"
		}
		'event', 'events', 'calendar', 'cal', 'ics' {
			"(f.entry_kind = 'event' OR f.name_lower LIKE '%.ics' OR f.name_lower LIKE '%.ical')"
		}
		'contact', 'contacts', 'vcard', 'vcf' {
			"(f.entry_kind = 'contact' OR f.name_lower LIKE '%.vcf' OR f.name_lower LIKE '%.vcard')"
		}
		'ebook', 'book', 'books' {
			"f.name_lower LIKE '%.epub'"
		}
		'wiki', 'zim' {
			"f.name_lower LIKE '%.zim'"
		}
		'html', 'web' {
			"(f.name_lower LIKE '%.html' OR f.name_lower LIKE '%.htm' OR f.name_lower LIKE '%.xhtml')"
		}
		'office' {
			"(f.name_lower LIKE '%.docx' OR f.name_lower LIKE '%.pptx' OR f.name_lower LIKE '%.xlsx' OR f.name_lower LIKE '%.odt' OR f.name_lower LIKE '%.ods' OR f.name_lower LIKE '%.odp' OR f.name_lower LIKE '%.odg' OR f.name_lower LIKE '%.odf')"
		}
		'slides', 'slide', 'presentation' {
			"(f.name_lower LIKE '%.pptx' OR f.name_lower LIKE '%.odp')"
		}
		'dir', 'folder' {
			'f.is_dir = 1'
		}
		'file' {
			'1 = 1'
		}
		else {
			idx := *next_p
			unsafe { (*next_p)++ }
			params << '%.${escape_like(t)}'
			"f.name_lower LIKE ?${idx} ESCAPE '\\'"
		}
	}
}

fn sql_source_expr(s string, mut next_p &int, mut params []string) string {
	return match s {
		'file', 'files' {
			"(f.entry_kind IN ('', 'file', 'doc', 'image', 'dir') OR f.is_dir = 1)"
		}
		'doc', 'docs' {
			"f.entry_kind = 'doc'"
		}
		'image', 'images' {
			"f.entry_kind = 'image'"
		}
		'event', 'calendar' {
			"f.entry_kind = 'event'"
		}
		'contact', 'contacts' {
			"f.entry_kind = 'contact'"
		}
		'note', 'notes' {
			"f.entry_kind = 'note'"
		}
		'dir', 'dirs' {
			'f.is_dir = 1'
		}
		else {
			idx := *next_p
			unsafe { *next_p += 2 }
			params << s
			params << '%${escape_like(s)}%'
			"(f.entry_kind = ?${idx} OR lower(f.path) LIKE ?${idx + 1} ESCAPE '\\')"
		}
	}
}

// Build SQL WHERE clauses (against alias `f` = `files`) to push `after:`, `before:`, `type:`, `-type:`, `in:`, `-in:` into SQLite.
fn build_sql_filter_clauses(parsed &domain.ParsedQuery, start_param int) (string, []string) {
	mut clauses := []string{}
	mut params := []string{}
	mut next_p := start_param

	if parsed.has_after {
		clauses << "(CASE WHEN f.mtime > 100000000000 THEN f.mtime / 1000000000 ELSE f.mtime END) >= CAST(?${next_p} AS INTEGER)"
		params << parsed.after_timestamp.str()
		next_p++
	}
	if parsed.has_before {
		clauses << "(CASE WHEN f.mtime > 100000000000 THEN f.mtime / 1000000000 ELSE f.mtime END) < CAST(?${next_p} AS INTEGER)"
		params << parsed.before_timestamp.str()
		next_p++
	}
	if parsed.types.len > 0 {
		mut type_or := []string{}
		for t in parsed.types {
			type_or << sql_type_expr(t, mut &next_p, mut params)
		}
		clauses << '(${type_or.join(' OR ')})'
	}
	for t in parsed.excluded_types {
		clauses << 'NOT (${sql_type_expr(t, mut &next_p, mut params)})'
	}
	if parsed.sources.len > 0 {
		mut src_or := []string{}
		for s in parsed.sources {
			src_or << sql_source_expr(s, mut &next_p, mut params)
		}
		clauses << '(${src_or.join(' OR ')})'
	}
	for s in parsed.excluded_sources {
		clauses << 'NOT (${sql_source_expr(s, mut &next_p, mut params)})'
	}

	return clauses.join(' AND '), params
}

fn run_fts_tiers(db &sqlite.DB, queries []string, is_and_flags []bool, selected_toks []string, limit int, filter_sql string, filter_params []string, mut fts_hits map[string]FtsHit, mut matched_slots map[string]map[string]bool) {
	fts_lim := (limit * 2).str()
	page_lim := (limit * 3).str()
	has_filter := filter_sql.len > 0
	for qi, fq in queries {
		is_and := is_and_flags[qi]
		if !is_and && ((selected_toks.len >= 3 && fts_hits.len >= 1) || fts_hits.len >= 2) {
			break
		}
		mut f_params := [fq, fts_lim]
		if has_filter {
			f_params << filter_params
		}
		files_sql := if has_filter {
			'SELECT files_fts.path, bm25(files_fts, 0.0, 10.0, 1.0) AS rank
			FROM files_fts
			JOIN files f ON f.path = files_fts.path
			WHERE files_fts MATCH ?1 AND ${filter_sql}
			ORDER BY rank LIMIT CAST(?2 AS INTEGER)'
		} else {
			'SELECT path, bm25(files_fts, 0.0, 10.0, 1.0) AS rank
			FROM files_fts WHERE files_fts MATCH ?1 ORDER BY rank LIMIT CAST(?2 AS INTEGER)'
		}
		for row in db.exec_param_many(files_sql, f_params) or { [] } {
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

		mut p_params := [fq, page_lim]
		if has_filter {
			p_params << filter_params
		}
		pages_sql := if has_filter {
			'SELECT pdf_pages_fts.path, pdf_pages_fts.page_no, bm25(pdf_pages_fts) AS rank
			FROM pdf_pages_fts
			JOIN files f ON f.path = pdf_pages_fts.path
			WHERE pdf_pages_fts MATCH ?1 AND ${filter_sql}
			ORDER BY rank LIMIT CAST(?2 AS INTEGER)'
		} else {
			'SELECT path, page_no, bm25(pdf_pages_fts) AS rank
			FROM pdf_pages_fts WHERE pdf_pages_fts MATCH ?1 ORDER BY rank LIMIT CAST(?2 AS INTEGER)'
		}
		for row in db.exec_param_many(pages_sql, p_params) or { [] } {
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

fn score_trigram_body(tok string, body string) (f64, string) {
	mut best_sim, mut best_line := 0.0, ''
	for line in body.split_into_lines() {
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
	return best_sim, best_line
}

// Trigram typo fallback across BOTH paged documents (pdf_pages_trigram) AND plain-text/Office/image docs (files_trigram).
fn search_trigram_all(db &sqlite.DB, unique_toks []string, limit int, filter_sql string, filter_params []string, mut matched_slots map[string]map[string]bool) map[string]FtsHit {
	mut best := map[string]FtsHit{}
	max_rows := if limit * 4 < 24 { 24 } else if limit * 4 > 80 { 80 } else { limit * 4 }
	max_t := if unique_toks.len < 6 { unique_toks.len } else { 6 }
	has_filter := filter_sql.len > 0

	for tok in unique_toks[..max_t] {
		runes := tok.runes()
		if runes.len < 4 {
			continue
		}
		mut seen_g := map[string]bool{}
		mut grams := []string{}
		for i := 0; i + 3 <= runes.len && grams.len < 8; i++ {
			g := runes[i..i + 3].string().replace('"', '""')
			if !seen_g[g] {
				seen_g[g] = true
				grams << '"${g}"'
			}
		}
		if grams.len == 0 {
			continue
		}
		gram_q := grams.join(' OR ')
		mut params := [gram_q, max_rows.str()]
		if has_filter {
			params << filter_params
		}

		// 1. Paged documents (PDFs, handwritten notes, ZIM, ICS/VCF)
		pages_sql := if has_filter {
			'SELECT p.path, p.page_no, p.body
			FROM pdf_pages_trigram t
			JOIN pdf_pages p ON p.id = t.rowid
			JOIN files f ON f.path = p.path
			WHERE pdf_pages_trigram MATCH ?1 AND ${filter_sql}
			LIMIT CAST(?2 AS INTEGER)'
		} else {
			'SELECT p.path, p.page_no, p.body
			FROM pdf_pages_trigram t
			JOIN pdf_pages p ON p.id = t.rowid
			WHERE pdf_pages_trigram MATCH ?1 LIMIT CAST(?2 AS INTEGER)'
		}
		for row in db.exec_param_many(pages_sql, params) or { [] } {
			p, page_no := row.vals[0], row.vals[1].int()
			best_sim, best_line := score_trigram_body(tok, row.vals[2])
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

		// 2. Non-paged documents (Markdown, plain text, HTML, DOCX/PPTX/XLSX/EPUB, image OCR)
		files_sql := if has_filter {
			'SELECT t.path, t.title, t.body
			FROM files_trigram t
			JOIN files f ON f.path = t.path
			WHERE files_trigram MATCH ?1 AND ${filter_sql}
			LIMIT CAST(?2 AS INTEGER)'
		} else {
			'SELECT path, title, body
			FROM files_trigram
			WHERE files_trigram MATCH ?1 LIMIT CAST(?2 AS INTEGER)'
		}
		for row in db.exec_param_many(files_sql, params) or { [] } {
			p := row.vals[0]
			combined := if row.vals[1].len > 0 { '${row.vals[1]}\n${row.vals[2]}' } else { row.vals[2] }
			best_sim, best_line := score_trigram_body(tok, combined)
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
					page_no: 0
					is_tri:  true
				}
			}
		}
	}
	return best
}

fn enrich_top_hits(db sqlite.DB, mut scored []domain.SearchHit, raw_query_norm string, q_tokens []string) {
	mut non_paged := []string{}
	mut paged_paths := []string{}
	mut paged_seen := map[string]bool{}
	for item in scored {
		if item.page > 0 {
			if !paged_seen[item.path] {
				paged_seen[item.path] = true
				paged_paths << item.path
			}
		} else if !item.path.to_lower().ends_with('.pdf') && !item.path.to_lower().ends_with('.zim')
			&& !fs.is_note_document_path(item.path) {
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

	// Batch-load paged rows in a single query instead of N+1 queries per hit.
	mut page_bodies := map[string]string{}
	mut page_previews := map[string]string{}
	if paged_paths.len > 0 {
		mut conds := []string{}
		mut params := []string{}
		mut idx := 1
		for item in scored {
			if item.page > 0 {
				conds << '(path = ?${idx} AND page_no = CAST(?${idx + 1} AS INTEGER))'
				params << item.path
				params << item.page.str()
				idx += 2
			}
		}
		if conds.len > 0 {
			for row in db.exec_param_many('SELECT path, page_no, body, preview_path FROM pdf_pages WHERE ${conds.join(' OR ')}',
				params) or { [] } {
				if row.vals.len >= 4 {
					key := '${row.vals[0]}\x00${row.vals[1]}'
					page_bodies[key] = row.vals[2]
					page_previews[key] = row.vals[3]
				}
			}
		}
	}

	for mut item in scored {
		if item.page > 0 {
			key := '${item.path}\x00${item.page}'
			if body := page_bodies[key] {
				prev := page_previews[key]
				if prev.len > 0 {
					item.preview = prev
				}
				ph, snip := domain.inspect_passage_and_phrase('', body, raw_query_norm, q_tokens,
					item.snippet)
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
			ph, snip := domain.inspect_passage_and_phrase(fts_titles[item.path], body, raw_query_norm,
				q_tokens, item.snippet)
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
