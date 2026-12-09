module store

import db.sqlite
import math
import os
import domain
import fs

struct FileMeta {
	is_dir bool
	mtime  i64
	size   u64
}

struct FtsHit {
	bm25    f64
	snippet string
	is_and  bool
}

struct TrigramHit {
	score   f64
	snippet string
}

struct BestChunk {
	similarity f32
	page_no    int
	snippet    string
}

struct FuzzyCand {
	sim  f64
	term string
	idf  f64
}

@[inline]
fn hex_nibble(c u8) int {
	if c >= `0` && c <= `9` {
		return int(c - `0`)
	}
	if c >= `a` && c <= `f` {
		return int(c - `a`) + 10
	}
	if c >= `A` && c <= `F` {
		return int(c - `A`) + 10
	}
	return -1
}

@[inline]
fn decode_hex_f32_le(hex_str string, idx int) ?f32 {
	off := idx * 8
	h0 := hex_nibble(hex_str[off])
	h1 := hex_nibble(hex_str[off + 1])
	h2 := hex_nibble(hex_str[off + 2])
	h3 := hex_nibble(hex_str[off + 3])
	h4 := hex_nibble(hex_str[off + 4])
	h5 := hex_nibble(hex_str[off + 5])
	h6 := hex_nibble(hex_str[off + 6])
	h7 := hex_nibble(hex_str[off + 7])
	if (h0 | h1 | h2 | h3 | h4 | h5 | h6 | h7) < 0 {
		return none
	}
	b0 := u32((h0 << 4) | h1)
	b1 := u32((h2 << 4) | h3)
	b2 := u32((h4 << 4) | h5)
	b3 := u32((h6 << 4) | h7)
	bits := b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
	return math.f32_from_bits(bits)
}

pub fn (r &SqliteIndexRepository) list_recent_files(limit int) ![]domain.SearchHit {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	lim := if limit < 1 {
		1
	} else if limit > 500 {
		500
	} else {
		limit
	}
	files := sql db {
		select from FileRow order by mtime desc limit lim
	}!
	mut has_body_map := map[string]bool{}
	if files.len > 0 {
		paths := files.map(it.path)
		metas := sql db {
			select from DocMetaRow where path in paths
		}!
		for m in metas {
			has_body_map[m.path] = m.has_body != 0
		}
	}
	mut hits := []domain.SearchHit{cap: files.len}
	for f in files {
		p := f.path
		is_dir := f.is_dir != 0
		has_body := has_body_map[p]
		is_img := !is_dir && domain.is_image_extension(p)
		source := if is_dir {
			'dir'
		} else if is_img {
			'image'
		} else if has_body {
			'doc'
		} else {
			'file'
		}
		hits << domain.SearchHit{
			path:        p
			name:        os.base(p)
			source:      source
			score:       1.0
			coverage:    1.0
			is_dir:      is_dir
			mtime:       f.mtime
			size:        if f.size > 0 { u64(f.size) } else { u64(0) }
			has_explain: true
			explain:     domain.ScoreBreakdown{
				final_score:         1.0
				coverage:            1.0
				coverage_multiplier: 1.0
				channels:            ['filter']
			}
		}
	}
	return hits
}

pub fn (r &SqliteIndexRepository) semantic_search(query_vector []f32, model_id string, modality string, limit int) ![]domain.SearchHit {
	if query_vector.len == 0 {
		return []domain.SearchHit{}
	}
	mut q_norm_sq := f32(0.0)
	for v in query_vector {
		if math.is_nan(f64(v)) || math.is_inf(f64(v), 0) {
			return []domain.SearchHit{}
		}
		q_norm_sq += v * v
	}
	query_norm := f32(math.sqrt(f64(q_norm_sq)))
	if query_norm <= 1e-6 {
		return []domain.SearchHit{}
	}

	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	rows := sql db {
		select path, page_no, snippet, dimensions, vector from EmbeddingVectorRow
		where model_id == model_id && modality == modality
	}!

	min_sim := if modality == 'clip' { f32(0.22) } else { f32(0.30) }
	q_len := query_vector.len
	expected_hex_len := q_len * 8
	mut best_by_path := map[string]BestChunk{}

	for row in rows {
		if row.dimensions != q_len || row.vector.len != expected_hex_len {
			continue
		}
		mut dot := f32(0.0)
		mut norm_sq := f32(0.0)
		mut valid := true
		for i := 0; i < q_len; i++ {
			v := decode_hex_f32_le(row.vector, i) or {
				valid = false
				break
			}
			if math.is_nan(f64(v)) || math.is_inf(f64(v), 0) {
				valid = false
				break
			}
			dot += query_vector[i] * v
			norm_sq += v * v
		}
		if !valid || norm_sq <= 1e-12 {
			continue
		}
		sim := dot / (query_norm * f32(math.sqrt(f64(norm_sq))))
		if sim < min_sim {
			continue
		}
		if prev := best_by_path[row.path] {
			if sim <= prev.similarity {
				continue
			}
		}
		best_by_path[row.path] = BestChunk{
			similarity: sim
			page_no:    row.page_no or { 0 }
			snippet:    row.snippet
		}
	}

	if best_by_path.len == 0 {
		return []domain.SearchHit{}
	}

	matched_paths := best_by_path.keys()
	mut file_map := map[string]FileRow{}
	for start := 0; start < matched_paths.len; start += 500 {
		end := if start + 500 < matched_paths.len { start + 500 } else { matched_paths.len }
		batch := matched_paths[start..end].clone()
		file_rows := sql db {
			select from FileRow where path in batch
		}!
		for f in file_rows {
			file_map[f.path] = f
		}
	}

	mut scored := []domain.SearchHit{cap: file_map.len}
	for p, best in best_by_path {
		f := file_map[p] or { continue }
		is_dir := f.is_dir != 0
		is_img := !is_dir && domain.is_image_extension(p)
		sim64 := f64(best.similarity)
		clean := domain.collapse_whitespace(best.snippet)
		snip := if clean.runes().len > 160 {
			'${domain.take_runes(clean, 160)}…'
		} else {
			clean
		}
		source := if is_dir {
			'dir'
		} else if is_img {
			'image'
		} else {
			'doc'
		}
		scored << domain.SearchHit{
			path:        p
			name:        os.base(p)
			source:      source
			score:       sim64
			vec:         domain.round3(sim64)
			coverage:    1.0
			snippet:     snip
			is_dir:      is_dir
			page:        best.page_no
			mtime:       f.mtime
			size:        if f.size > 0 { u64(f.size) } else { u64(0) }
			has_explain: true
			explain:     domain.ScoreBreakdown{
				dense_vector_sim:    domain.round3(sim64)
				final_score:         domain.round3(sim64)
				coverage:            1.0
				coverage_multiplier: 1.0
				channels:            ['vector:${modality}']
			}
		}
	}
	scored.sort(a.score > b.score)
	lim := if limit > 0 { limit } else { 1 }
	if scored.len > lim {
		scored = scored[..lim].clone()
	}

	// Populate OCR snippets for top CLIP image hits via PK lookup.
	for mut hit in scored {
		if hit.snippet.len == 0 && hit.source == 'image' {
			hit_path := hit.path
			imgs := sql db {
				select ocr_text from ImageCacheRow where path == hit_path limit 1
			} or { continue }
			if imgs.len > 0 {
				clean := domain.collapse_whitespace(imgs[0].ocr_text)
				if clean.len > 0 {
					hit.snippet = if clean.runes().len > 160 {
						'${domain.take_runes(clean, 160)}…'
					} else {
						clean
					}
				}
			}
		}
	}
	return scored
}

fn format_fts_term(tok string) string {
	if tok.runes().len >= 4 {
		return '"${tok}"*'
	}
	return '"${tok}"'
}

struct TokIdxLen {
	idx int
	len int
}

fn select_fts_tokens(unique_toks []string, max_tokens int) []string {
	if unique_toks.len <= max_tokens {
		return unique_toks.clone()
	}
	mut idx_len := []TokIdxLen{cap: unique_toks.len}
	for i, t in unique_toks {
		idx_len << TokIdxLen{
			idx: i
			len: t.runes().len
		}
	}
	idx_len.sort_with_compare(fn (a &TokIdxLen, b &TokIdxLen) int {
		if a.len != b.len {
			return if a.len > b.len { -1 } else { 1 }
		}
		return if a.idx < b.idx { -1 } else { 1 }
	})
	idx_len = idx_len[..max_tokens].clone()
	idx_len.sort(a.idx < b.idx)
	mut out := []string{cap: max_tokens}
	for pair in idx_len {
		out << unique_toks[pair.idx]
	}
	return out
}

pub fn (r &SqliteIndexRepository) search(query string, limit int, mode string) ![]domain.SearchHit {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	q_tokens := domain.tokenize_content(query)
	q_lower := query.to_lower()

	mut meta_map := map[string]FileMeta{}
	mut fname_scores := map[string]f64{}
	file_rows := sql db {
		select from FileRow
	}!
	for f in file_rows {
		p := f.path
		meta_map[p] = FileMeta{
			is_dir: f.is_dir != 0
			mtime:  f.mtime
			size:   if f.size > 0 { u64(f.size) } else { u64(0) }
		}
		if mode != 'content' {
			fs_score := domain.score_filename_match(p, os.base(p), q_lower, q_tokens)
			if fs_score > 0.0 {
				fname_scores[p] = fs_score
			}
		}
	}

	if mode == 'files' {
		mut hits := []domain.SearchHit{cap: fname_scores.len}
		for p, sc in fname_scores {
			m := meta_map[p]
			src := if m.is_dir {
				'dir'
			} else if domain.is_image_extension(p) {
				'image'
			} else {
				'file'
			}
			hits << domain.SearchHit{
				path:        p
				name:        os.base(p)
				source:      src
				score:       sc
				coverage:    1.0
				is_dir:      m.is_dir
				mtime:       m.mtime
				size:        m.size
				has_explain: true
				explain:     domain.ScoreBreakdown{
					filename_bonus:      domain.round2(sc)
					coverage:            1.0
					coverage_multiplier: 1.0
					final_score:         domain.round2(sc)
					channels:            ['filename']
				}
			}
		}
		hits.sort(a.score > b.score)
		if hits.len > limit {
			hits = hits[..limit].clone()
		}
		return hits
	}

	mut seen := map[string]bool{}
	mut unique_toks := []string{}
	for t in q_tokens {
		if !seen[t] {
			seen[t] = true
			unique_toks << t
		}
	}

	// 1. Sparse TF-IDF query expansion + postings dot product.
	mut raw_weights := map[string]f64{}
	mut term_slots := map[string][]string{}
	for tok in unique_toks {
		key := 'w:${tok}'
		idf_rows := sql db {
			select from IdfStatRow where term == key limit 1
		}!
		if idf_rows.len > 0 {
			raw_weights[key] = idf_rows[0].idf
			term_slots[key] = [tok]
		} else if tok.runes().len >= 4 {
			prefix := domain.take_runes(tok, 2)
			like_pat := 'w:${prefix}%'
			like_rows := sql db {
				select from IdfStatRow where term like like_pat limit 400
			}!
			mut cands := []FuzzyCand{}
			for lr in like_rows {
				cw := lr.term.all_after('w:')
				sim := if cw.starts_with(tok) {
					0.92
				} else {
					domain.fuzzy_token_similarity(tok, cw)
				}
				if sim >= 0.78 {
					cands << FuzzyCand{
						sim:  sim
						term: lr.term
						idf:  lr.idf
					}
				}
			}
			cands.sort(a.sim > b.sim)
			max_c := if cands.len < 3 { cands.len } else { 3 }
			for i := 0; i < max_c; i++ {
				w := cands[i].idf * 0.85 * cands[i].sim
				if w > raw_weights[cands[i].term] {
					raw_weights[cands[i].term] = w
				}
				term_slots[cands[i].term] << tok
			}
		}
	}
	for i := 0; i + 1 < q_tokens.len; i++ {
		bk := 'b:${q_tokens[i]}_${q_tokens[i + 1]}'
		bg_rows := sql db {
			select from IdfStatRow where term == bk limit 1
		}!
		if bg_rows.len > 0 {
			raw_weights[bk] = bg_rows[0].idf * 1.35
		}
	}

	mut norm_sq := 0.0
	for _, w in raw_weights {
		norm_sq += w * w
	}
	if norm_sq > 1e-24 {
		inv := 1.0 / math.sqrt(norm_sq)
		for k, w in raw_weights {
			raw_weights[k] = w * inv
		}
	}

	mut cos_scores := map[string]f64{}
	mut matched_slots := map[string]map[string]bool{}
	for term, qw in raw_weights {
		slots := term_slots[term]
		post_rows := sql db {
			select path, weight from TermPostingRow where term == term
		}!
		for pr in post_rows {
			p := pr.path
			cos_scores[p] += qw * pr.weight
			if slots.len > 0 {
				if p !in matched_slots {
					matched_slots[p] = map[string]bool{}
				}
				for s in slots {
					matched_slots[p][s] = true
				}
			}
		}
	}

	// 2. FTS5 BM25 search with corrected 3-column weights (path=0, title=10, body=1).
	mut fts_hits := map[string]FtsHit{}
	selected_toks := select_fts_tokens(unique_toks, 18)
	if selected_toks.len > 0 {
		quoted := selected_toks.map(format_fts_term(it))
		mut queries := [quoted.join(' AND ')]
		mut is_and_flags := [true]
		if quoted.len > 1 {
			queries << quoted.join(' OR ')
			is_and_flags << false
		}
		fts_lim := (limit * 3).str()
		for qi, fq in queries {
			is_and := is_and_flags[qi]
			if !is_and && fts_hits.len >= 5 {
				break
			}
			fts_rows := db.exec_param_many("SELECT path, bm25(files_fts, 0.0, 10.0, 1.0) AS rank,
				snippet(files_fts, 2, '', '', '…', 18) AS snip
				FROM files_fts WHERE files_fts MATCH ?1 ORDER BY rank LIMIT CAST(?2 AS INTEGER)",
				[fq, fts_lim]) or { continue }
			for row in fts_rows {
				p := row.vals[0]
				rank := row.vals[1].f64()
				bm25_pos := if -rank > 0.0 { -rank } else { 0.0 }
				snip := domain.collapse_whitespace(row.vals[2])
				mut upd := true
				if prev := fts_hits[p] {
					upd = (is_and && !prev.is_and) || bm25_pos > prev.bm25
				}
				if upd {
					fts_hits[p] = FtsHit{
						bm25:    bm25_pos
						snippet: snip
						is_and:  is_and
					}
				}
				if is_and {
					if p !in matched_slots {
						matched_slots[p] = map[string]bool{}
					}
					for t in selected_toks {
						matched_slots[p][t] = true
					}
				}
			}
		}
	}

	// 3. Smart OCR-typo trigram fallback (only when FTS hits are sparse or token missed idf_stats).
	mut trigram_hits := map[string]TrigramHit{}
	mut trigram_toks := []string{}
	if fts_hits.len < 5 {
		trigram_toks = unique_toks.clone()
	} else {
		for t in unique_toks {
			if 'w:${t}' !in raw_weights {
				trigram_toks << t
			}
		}
	}
	if trigram_toks.len > 0 {
		trigram_hits = search_trigram_pages(&db, trigram_toks, limit, mut matched_slots)
	}

	// 4. Combine candidates and score.
	total_slots := f64(if unique_toks.len > 0 { unique_toks.len } else { 1 })
	mut cand_set := map[string]bool{}
	for p, _ in cos_scores {
		cand_set[p] = true
	}
	for p, _ in fts_hits {
		cand_set[p] = true
	}
	for p, _ in trigram_hits {
		cand_set[p] = true
	}
	if mode != 'content' {
		for p, _ in fname_scores {
			cand_set[p] = true
		}
	}

	mut scored := []domain.SearchHit{}
	for p, _ in cand_set {
		cos_sim := cos_scores[p]
		has_fts := p in fts_hits
		has_tri := p in trigram_hits
		f_bonus := if mode == 'content' { 0.0 } else { fname_scores[p] }
		if cos_sim < 0.04 && !has_fts && !has_tri && f_bonus <= 0.0 {
			continue
		}
		mut n_matched := if p in matched_slots { matched_slots[p].len } else { 0 }
		if n_matched == 0 && (has_fts || has_tri || f_bonus > 0.0) {
			n_matched = 1
		}
		cov := math.min(f64(n_matched) / total_slots, 1.0)
		mut bm25_raw := 0.0
		mut fts_matched := false
		mut fts_is_and := false
		mut trigram_only := false
		mut snip := ''
		if has_fts {
			fh := fts_hits[p]
			bm25_raw = fh.bm25
			fts_matched = true
			fts_is_and = fh.is_and
			snip = fh.snippet
		} else if has_tri {
			th := trigram_hits[p]
			bm25_raw = th.score
			fts_matched = true
			trigram_only = true
			snip = th.snippet
		}
		mut b := domain.compute_lexical_breakdown(cos_sim, bm25_raw, fts_matched, fts_is_and,
			total_slots, cov, f_bonus)
		if trigram_only {
			for i, ch in b.channels {
				if ch == 'bm25' {
					b.channels[i] = 'trigram'
				}
			}
		} else if has_tri && 'trigram' !in b.channels {
			b.channels << 'trigram'
		}
		m := meta_map[p]
		is_img := !m.is_dir && domain.is_image_extension(p)
		src := if m.is_dir {
			'dir'
		} else if is_img {
			'image'
		} else if cos_sim >= 0.04 || has_fts || has_tri {
			'doc'
		} else {
			'file'
		}
		scored << domain.SearchHit{
			path:        p
			name:        os.base(p)
			source:      src
			score:       b.final_score
			vec:         b.tfidf_cosine
			fts:         b.bm25_raw
			coverage:    b.coverage
			snippet:     snip
			is_dir:      m.is_dir
			mtime:       m.mtime
			size:        m.size
			has_explain: true
			explain:     b
		}
	}

	scored.sort(a.score > b.score)
	pool := if limit * 2 < 40 {
		40
	} else if limit * 2 > 120 {
		120
	} else {
		limit * 2
	}
	if scored.len > pool {
		scored = scored[..pool].clone()
	}

	raw_query_norm := domain.collapse_whitespace(q_lower)
	enrich_search_hits(db, mut scored, raw_query_norm, q_tokens)
	scored.sort(a.score > b.score)
	if scored.len > limit {
		scored = scored[..limit].clone()
	}
	return scored
}

fn search_trigram_pages(db &sqlite.DB, unique_toks []string, limit int, mut matched_slots map[string]map[string]bool) map[string]TrigramHit {
	mut best_per_path_tok := map[string]map[string]TrigramHit{}
	max_rows := if limit * 6 < 30 {
		30
	} else if limit * 6 > 120 {
		120
	} else {
		limit * 6
	}
	max_t := if unique_toks.len < 8 { unique_toks.len } else { 8 }
	for ti := 0; ti < max_t; ti++ {
		tok := unique_toks[ti]
		runes := tok.runes()
		if runes.len < 4 {
			continue
		}
		mut seen_g := map[string]bool{}
		mut grams := []string{}
		for i := 0; i + 3 <= runes.len; i++ {
			g := runes[i..i + 3].string()
			if !seen_g[g] {
				seen_g[g] = true
				grams << '"${g}"'
				if grams.len >= 8 {
					break
				}
			}
		}
		if grams.len == 0 {
			continue
		}
		fts_q := grams.join(' OR ')
		thresh := domain.fuzzy_token_threshold(tok)
		rows := db.exec_param_many('SELECT path, body FROM pdf_pages_trigram WHERE pdf_pages_trigram MATCH ?1 ORDER BY bm25(pdf_pages_trigram) LIMIT CAST(?2 AS INTEGER)',
			[fts_q, max_rows.str()]) or { continue }
		for row in rows {
			p := row.vals[0]
			body := row.vals[1]
			mut best_sim := 0.0
			mut best_line := ''
			for line in body.split_into_lines() {
				clean := domain.collapse_whitespace(line)
				if clean.runes().len < 4 {
					continue
				}
				mut line_sim := 0.0
				for w in domain.extract_raw_tokens(clean) {
					s := domain.fuzzy_token_similarity(tok, w)
					if s > line_sim {
						line_sim = s
					}
				}
				if line_sim > best_sim {
					best_sim = line_sim
					best_line = domain.take_runes(clean, 120)
				}
			}
			if best_sim >= thresh {
				if p !in matched_slots {
					matched_slots[p] = map[string]bool{}
				}
				matched_slots[p][tok] = true
				if p !in best_per_path_tok {
					best_per_path_tok[p] = map[string]TrigramHit{}
				}
				mut upd := true
				if prev := best_per_path_tok[p][tok] {
					upd = best_sim > prev.score
				}
				if upd {
					best_per_path_tok[p][tok] = TrigramHit{
						score:   best_sim
						snippet: best_line
					}
				}
			}
		}
	}

	mut out := map[string]TrigramHit{}
	for p, tok_map in best_per_path_tok {
		mut total := 0.0
		mut snip := ''
		for _, th in tok_map {
			total += th.score * 3.5
			if snip.len == 0 && th.snippet.len > 0 {
				snip = th.snippet
			}
		}
		if total > 0.0 {
			out[p] = TrigramHit{
				score:   total
				snippet: snip
			}
		}
	}
	return out
}

fn query_candidate_pdf_pages(db &sqlite.DB, path string, raw_query_norm string, q_tokens []string) []domain.PageCandidate {
	mut seen := map[string]bool{}
	mut unique := []string{}
	for t in q_tokens {
		if !seen[t] {
			seen[t] = true
			unique << t
		}
	}
	selected := select_fts_tokens(unique, 16)
	if selected.len == 0 {
		return []domain.PageCandidate{}
	}
	mut queries := []string{}
	if raw_query_norm.runes().len >= 6 && selected.len >= 2 {
		esc := raw_query_norm.replace('"', ' ')
		queries << '"${esc}"'
	}
	terms := selected.map(format_fts_term(it))
	queries << terms.join(' AND ')
	if terms.len > 1 {
		queries << terms.join(' OR ')
	}
	for fq in queries {
		rows := db.exec_param_many('SELECT p.page_no, p.body, p.preview_path
			FROM pdf_pages_fts f
			JOIN pdf_pages p ON p.path = f.path AND p.page_no = f.page_no
			WHERE f.path = ?1 AND pdf_pages_fts MATCH ?2
			ORDER BY bm25(pdf_pages_fts)
			LIMIT 12',
			[path, fq]) or { continue }
		if rows.len > 0 {
			mut pages := []domain.PageCandidate{cap: rows.len}
			for row in rows {
				pages << domain.PageCandidate{
					page_no: row.vals[0].int()
					body:    row.vals[1]
					preview: row.vals[2]
				}
			}
			return pages
		}
	}
	return []domain.PageCandidate{}
}

fn enrich_search_hits(db sqlite.DB, mut scored []domain.SearchHit, raw_query_norm string, q_tokens []string) {
	mut non_paged := []string{}
	mut np_set := map[string]bool{}
	for item in scored {
		is_paged := item.path.to_lower().ends_with('.pdf') || fs.is_note_document_path(item.path)
		if !is_paged && !np_set[item.path] {
			np_set[item.path] = true
			non_paged << item.path
		}
	}

	mut fts_titles := map[string]string{}
	mut fts_bodies := map[string]string{}
	if non_paged.len > 0 {
		for start := 0; start < non_paged.len; start += 500 {
			end := if start + 500 < non_paged.len { start + 500 } else { non_paged.len }
			batch := non_paged[start..end].clone()
			fts_rows := sql db {
				select from FileFtsRow where path in batch
			} or { []FileFtsRow{} }
			for row in fts_rows {
				fts_titles[row.path] = row.title
				fts_bodies[row.path] = row.body
			}
		}
	}

	for mut item in scored {
		is_paged := item.path.to_lower().ends_with('.pdf') || fs.is_note_document_path(item.path)
		if !is_paged {
			if item.path in fts_bodies {
				title := fts_titles[item.path]
				body := fts_bodies[item.path]
				ph, snip := domain.inspect_passage_and_phrase(title, body, raw_query_norm,
					q_tokens, item.snippet)
				item.phrase = ph
				item.snippet = snip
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
			continue
		}

		mut pages := query_candidate_pdf_pages(&db, item.path, raw_query_norm, q_tokens)
		if pages.len == 0 {
			item_path := item.path
			pdf_rows := sql db {
				select page_no, body, preview_path from PdfPageRow where path == item_path order by page_no
			} or { []PdfPageRow{} }
			for pr in pdf_rows {
				pages << domain.PageCandidate{
					page_no: pr.page_no
					body:    pr.body
					preview: pr.preview_path
				}
			}
		}
		idx := domain.best_pdf_page(pages, raw_query_norm, q_tokens)
		if idx >= 0 {
			pg := pages[idx]
			item.page = pg.page_no
			if pg.preview.len > 0 {
				item.preview = pg.preview
			}
			ph, snip := domain.inspect_passage_and_phrase('', pg.body, raw_query_norm,
				q_tokens, '')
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
	}
}
