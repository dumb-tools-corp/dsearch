module store

import db.sqlite
import math
import os
import time
import domain

struct FtsHit {
	bm25    f64
	snippet string
	page_no int
	is_and  bool
	is_tri  bool
}

fn load_file_map(db sqlite.DB, paths []string) !map[string]FileRow {
	mut out := map[string]FileRow{}
	for start := 0; start < paths.len; start += 500 {
		end := if start + 500 < paths.len { start + 500 } else { paths.len }
		batch := paths[start..end].clone()
		for f in sql db {
			select from FileRow where path in batch
		}! {
			out[f.path] = f
		}
	}
	return out
}

fn truncate_snippet(s string) string {
	clean := domain.collapse_whitespace(s)
	return if clean.runes().len > 160 { '${domain.take_runes(clean, 160)}…' } else { clean }
}

pub fn (r &SqliteIndexRepository) list_recent_files(limit int) ![]domain.SearchHit {
	db := r.db
	lim := if limit < 1 { 1 } else if limit > 500 { 500 } else { limit }
	files := sql db {
		select from FileRow order by mtime desc limit lim
	}!
	mut hits := []domain.SearchHit{cap: files.len}
	for f in files {
		is_dir := f.is_dir != 0
		src := domain.resolve_entry_kind(f.path, is_dir, f.has_body != 0, f.entry_kind)
		hits << domain.SearchHit{
			path:        f.path
			name:        os.base(f.path)
			source:      src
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
	if query_vector.len == 0 || r.vec_conn == unsafe { nil } {
		return []domain.SearchHit{}
	}
	lim := if limit > 0 { limit } else { 1 }
	// Strict similarity floor so unrelated queries return zero matches instead of noise.
	min_sim := if modality == 'clip' { f32(0.25) } else { f32(0.35) }
	mut raw := []C.DsearchVecHitC{len: lim, init: C.DsearchVecHitC{
		path:    unsafe { nil }
		snippet: unsafe { nil }
	}}
	n := C.dsearch_vec_search(r.vec_conn, query_vector.data, query_vector.len, &char(model_id.str),
		&char(modality.str), min_sim, lim, raw.data)
	defer {
		C.dsearch_vec_free_hits(raw.data, n)
	}
	if n <= 0 {
		return []domain.SearchHit{}
	}
	mut paths := []string{cap: n}
	for i := 0; i < n; i++ {
		paths << unsafe { cstring_to_vstring(raw[i].path) }
	}
	db := r.db
	file_map := load_file_map(db, paths)!
	mut scored := []domain.SearchHit{cap: n}
	for i := 0; i < n; i++ {
		p := paths[i]
		f := file_map[p] or { continue }
		is_dir := f.is_dir != 0
		sim64 := f64(raw[i].sim)
		src := domain.resolve_entry_kind(p, is_dir, true, f.entry_kind)
		mut snip := truncate_snippet(unsafe { cstring_to_vstring(raw[i].snippet) })
		if snip.len == 0 && src == 'image' {
			imgs := sql db {
				select ocr_text from ImageCacheRow where path == p limit 1
			} or { []ImageCacheRow{} }
			if imgs.len > 0 && imgs[0].ocr_text.trim_space().len > 0 {
				snip = truncate_snippet(imgs[0].ocr_text)
			}
		}
		scored << domain.SearchHit{
			path:        p
			name:        os.base(p)
			source:      src
			score:       sim64
			vec:         domain.round3(sim64)
			coverage:    1.0
			snippet:     snip
			is_dir:      is_dir
			page:        raw[i].page_no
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
	return scored
}

pub fn (r &SqliteIndexRepository) search(query string, limit int, mode string) ![]domain.SearchHit {
	db := r.db
	q_tokens := domain.tokenize_content(query)
	q_lower := query.to_lower()
	unique_toks := dedup_tokens(q_tokens)

	// 1. O(log N) B-tree filename prefix scan (no full-table scan in default mode).
	mut fname_scores := map[string]f64{}
	mut file_map := map[string]FileRow{}
	if mode != 'content' {
		needle := if unique_toks.len > 0 { unique_toks[0] } else { q_lower.trim_space() }
		if needle.len > 0 {
			mut hi_bytes := needle.bytes()
			hi_bytes[hi_bytes.len - 1]++
			mut rows := db.exec_param_many('SELECT path, name_lower, mtime, size, is_dir, dev, ino, has_body, content_hash, entry_kind
				FROM files WHERE name_lower >= ?1 AND name_lower < ?2 LIMIT 200',
				[needle, hi_bytes.bytestr()])!
			if mode == 'files' && rows.len < limit {
				rows = db.exec_param('SELECT path, name_lower, mtime, size, is_dir, dev, ino, has_body, content_hash, entry_kind
					FROM files WHERE lower(path) LIKE ?1 LIMIT 300', '%${needle}%')!
			}
			for row in rows {
				p := row.vals[0]
				sc := domain.score_filename_match(p, os.base(p), q_lower, q_tokens)
				if sc > 0.0 {
					fname_scores[p] = sc
					file_map[p] = FileRow{
						path: p, name_lower: row.vals[1], mtime: row.vals[2].i64(),
						size: row.vals[3].i64(), is_dir: row.vals[4].int(),
						has_body: row.vals[7].int(), content_hash: row.vals[8],
						entry_kind: if row.vals.len > 9 { row.vals[9] } else { '' }
					}
				}
			}
		}
	}

	if mode == 'files' {
		mut hits := []domain.SearchHit{cap: fname_scores.len}
		for p, sc in fname_scores {
			f := file_map[p]
			is_dir := f.is_dir != 0
			hits << domain.SearchHit{
				path: p, name: os.base(p),
				source: domain.resolve_entry_kind(p, is_dir, false, f.entry_kind),
				score: sc, coverage: 1.0, is_dir: is_dir, mtime: f.mtime,
				size: if f.size > 0 { u64(f.size) } else { u64(0) }, has_explain: true,
				explain: domain.ScoreBreakdown{
					filename_bonus: domain.round2(sc), coverage: 1.0, coverage_multiplier: 1.0,
					final_score: domain.round2(sc), channels: ['filename']
				}
			}
		}
		hits.sort(a.score > b.score)
		return if hits.len > limit { hits[..limit].clone() } else { hits }
	}

	// 2. Multi-tier FTS5 BM25 (lemmatized + Porter stemmed): AND first, then selective OR.
	mut fts_hits := map[string]FtsHit{}
	mut matched_slots := map[string]map[string]bool{}
	selected_toks := select_fts_tokens(unique_toks, 18)
	if selected_toks.len > 0 {
		quoted := selected_toks.map(format_fts_term(it))
		mut queries := [quoted.join(' AND ')]
		mut is_and_flags := [true]
		if quoted.len > 1 {
			queries << select_fts_tokens(unique_toks, 5).map(format_fts_term(it)).join(' OR ')
			is_and_flags << false
		}
		run_fts_tiers(&db, queries, is_and_flags, selected_toks, limit, mut fts_hits, mut matched_slots)
	}

	// 3. OCR-typo trigram fallback only when FTS5 found zero matches.
	if fts_hits.len == 0 && unique_toks.len > 0 {
		for p, th in search_trigram_pages(&db, unique_toks, limit, mut matched_slots) {
			if p !in fts_hits {
				fts_hits[p] = th
			}
		}
	}

	// 4. Score, add gentle recency tie-breaker, and enrich top hits only.
	total_slots := f64(if unique_toks.len > 0 { unique_toks.len } else { 1 })
	mut cand_set := map[string]bool{}
	for p, _ in fts_hits {
		cand_set[p] = true
	}
	for p, _ in fname_scores {
		cand_set[p] = true
	}
	mut missing := []string{}
	for p, _ in cand_set {
		if p !in file_map {
			missing << p
		}
	}
	if missing.len > 0 {
		for k, v in load_file_map(db, missing)! {
			file_map[k] = v
		}
	}

	now_ns := time.now().unix_nano()
	mut scored := []domain.SearchHit{cap: cand_set.len}
	for p, _ in cand_set {
		has_fts := p in fts_hits
		f_bonus := fname_scores[p]
		if !has_fts && f_bonus <= 0.0 {
			continue
		}
		fh := fts_hits[p]
		n_matched := if p in matched_slots && matched_slots[p].len > 0 { matched_slots[p].len } else { 1 }
		cov := math.min(f64(n_matched) / total_slots, 1.0)
		// Drop low-coverage OR-only noise on multi-word queries when filename didn't match.
		if total_slots >= 2.0 && f_bonus <= 0.0 && has_fts && !fh.is_and && !fh.is_tri && cov < 0.50 {
			continue
		}
		mut b := domain.compute_lexical_breakdown(fh.bm25, has_fts, fh.is_and, total_slots, cov, f_bonus)
		if b.final_score < 25.0 {
			continue
		}
		if has_fts && fh.is_tri {
			for i, ch in b.channels {
				if ch == 'bm25' {
					b.channels[i] = 'trigram'
				}
			}
		}
		f := file_map[p]
		if f.mtime > 0 && now_ns > f.mtime && b.final_score >= 30.0 {
			age_days := (now_ns - f.mtime) / i64(86_400_000_000_000)
			if age_days <= 7 {
				b.final_score = domain.round2(b.final_score + 15.0)
			} else if age_days <= 30 {
				b.final_score = domain.round2(b.final_score + 5.0)
			}
		}
		is_dir := f.is_dir != 0
		scored << domain.SearchHit{
			path: p, name: os.base(p),
			source: domain.resolve_entry_kind(p, is_dir, has_fts, f.entry_kind),
			score: b.final_score, fts: b.bm25_raw, coverage: b.coverage, snippet: fh.snippet,
			is_dir: is_dir, page: fh.page_no, mtime: f.mtime,
			size: if f.size > 0 { u64(f.size) } else { u64(0) }, has_explain: true, explain: b
		}
	}

	scored.sort(a.score > b.score)
	pool := if limit < 10 { 10 } else if limit > 25 { 25 } else { limit }
	if scored.len > pool {
		scored = scored[..pool].clone()
	}
	enrich_top_hits(db, mut scored, domain.collapse_whitespace(q_lower), q_tokens)
	scored.sort(a.score > b.score)
	return if scored.len > limit { scored[..limit].clone() } else { scored }
}
