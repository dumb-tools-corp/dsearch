module app

import math
import config
import store
import domain
import fs
import ml

pub struct QueryService {
pub:
	repo &store.SqliteIndexRepository
	ml   &ml.MlEngine
}

pub fn format_hit_plain(hit &domain.SearchHit, with_explain bool) string {
	clean := fn (s string) string {
		return s.replace('\t', ' ').replace('\n', ' ').replace('\r', ' ').fields().join(' ')
	}
	snip := domain.take_runes(clean(hit.snippet), 160)
	mut line := '${clean(hit.path)}\t${clean(hit.source)}\t${clean(hit.name)}\t${snip}'
	if with_explain {
		exp := if hit.has_explain {
			domain.format_score_explanation(&hit.explain)
		} else {
			'score=${hit.score:.2f}'
		}
		line += '\t${exp}'
	}
	return line
}

pub fn (s &QueryService) search_image(image_path string, limit int) ![]domain.SearchHit {
	vec := s.ml.embed_image(image_path)!
	return s.repo.semantic_search(vec, ml.clip_model_id, 'clip', if limit > 0 { limit } else { 1 })
}

pub fn (s &QueryService) search_parsed(parsed &domain.ParsedQuery, limit int, mode string, semantic bool) ![]domain.SearchHit {
	text := parsed.text.trim_space()
	has_filters := parsed.has_filters()
	target_limit := if limit > 0 { limit } else { 1 }
	fetch_limit := if has_filters { math.max(target_limit * 6, 120) } else { target_limit }

	if text.runes().len < 2 {
		if !has_filters {
			return []domain.SearchHit{}
		}
		mut recent := s.repo.list_recent_files_filtered(parsed, math.max(fetch_limit, 200))!
		recent = recent.filter(parsed.matches_file(it.path, it.source, it.mtime))
		return if recent.len > target_limit { recent[..target_limit].clone() } else { recent }
	}

	mut hits := []domain.SearchHit{}
	if !semantic || mode == 'files' {
		hits = s.repo.search_filtered(parsed, fetch_limit, mode)!
	} else {
		vec_lim := if has_filters { math.max(fetch_limit * 5, 150) } else { math.max(fetch_limit * 5, 50) }
		has_text_emb := s.repo.has_any_embeddings(ml.text_model_id, 'text')
		has_clip_emb := parsed.allows_images() && s.repo.has_any_embeddings(ml.clip_model_id, 'clip')

		// Overlap MiniLM text embedding, CLIP text embedding, and SQLite lexical search only when models exist.
		mut channels := [][]domain.SearchHit{}
		if has_text_emb && has_clip_emb {
			embed_task := spawn fn (engine &ml.MlEngine, q string) []f32 {
				return engine.embed_document(q) or { []f32{} }
			}(s.ml, text)
			clip_task := spawn fn (engine &ml.MlEngine, q string) []f32 {
				return engine.embed_clip_text(q) or { []f32{} }
			}(s.ml, text)
			channels << s.repo.search_filtered(parsed, math.max(fetch_limit * 3, 30), mode)!
			vec := embed_task.wait()
			if vec.len > 0 {
				if vec_hits := s.repo.semantic_search(vec, ml.text_model_id, 'text', vec_lim) {
					channels << vec_hits
				}
			}
			cvec := clip_task.wait()
			if cvec.len > 0 {
				if clip_hits := s.repo.semantic_search(cvec, ml.clip_model_id, 'clip', vec_lim) {
					channels << clip_hits
				}
			}
		} else if has_text_emb {
			embed_task := spawn fn (engine &ml.MlEngine, q string) []f32 {
				return engine.embed_document(q) or { []f32{} }
			}(s.ml, text)
			channels << s.repo.search_filtered(parsed, math.max(fetch_limit * 3, 30), mode)!
			vec := embed_task.wait()
			if vec.len > 0 {
				if vec_hits := s.repo.semantic_search(vec, ml.text_model_id, 'text', vec_lim) {
					channels << vec_hits
				}
			}
		} else if has_clip_emb {
			clip_task := spawn fn (engine &ml.MlEngine, q string) []f32 {
				return engine.embed_clip_text(q) or { []f32{} }
			}(s.ml, text)
			channels << s.repo.search_filtered(parsed, math.max(fetch_limit * 3, 30), mode)!
			cvec := clip_task.wait()
			if cvec.len > 0 {
				if clip_hits := s.repo.semantic_search(cvec, ml.clip_model_id, 'clip', vec_lim) {
					channels << clip_hits
				}
			}
		} else {
			channels << s.repo.search_filtered(parsed, math.max(fetch_limit * 3, 30), mode)!
		}
		hits = reciprocal_rank_fusion(channels, fetch_limit)
	}

	if has_filters {
		hits = hits.filter(parsed.matches_file(it.path, it.source, it.mtime))
	}
	return if hits.len > target_limit { hits[..target_limit].clone() } else { hits }
}

struct FusedEntry {
mut:
	hit domain.SearchHit
	rrf f64
}

pub fn reciprocal_rank_fusion(channels [][]domain.SearchHit, limit int) []domain.SearchHit {
	mut fused := map[string]FusedEntry{}
	for channel in channels {
		for rank, hit in channel {
			mut contrib := 1.0 / (60.0 + f64(rank) + 1.0)
			if hit.phrase {
				contrib += 0.025
			}
			if hit.has_explain {
				if hit.explain.filename_bonus >= 900.0 {
					contrib += 0.025
				} else if hit.explain.filename_bonus >= 540.0 {
					contrib += 0.015
				}
			}
			inc_dense := if hit.has_explain { hit.explain.dense_vector_sim } else { 0.0 }
			if inc_dense >= 0.35 {
				contrib += (inc_dense - 0.30) * 0.05
			}
			if hit.path !in fused {
				fused[hit.path] = FusedEntry{
					hit: hit
					rrf: contrib
				}
				continue
			}
			mut e := fused[hit.path]
			e.rrf += contrib
			prefer_sem := inc_dense >= 0.60 && !e.hit.phrase
				&& (e.hit.coverage < 0.70 || e.hit.snippet.len == 0)
			if (e.hit.snippet.len == 0 || prefer_sem) && hit.snippet.len > 0 {
				e.hit.snippet = hit.snippet
			}
			if e.hit.preview.len == 0 && hit.preview.len > 0 {
				e.hit.preview = hit.preview
			}
			if (e.hit.page == 0 || prefer_sem) && hit.page > 0 {
				e.hit.page = hit.page
			}
			if e.hit.line == 0 && hit.line > 0 {
				e.hit.line = hit.line
			}
			if e.hit.mtime == 0 {
				e.hit.mtime = hit.mtime
			}
			if e.hit.size == 0 {
				e.hit.size = hit.size
			}
			e.hit.vec = math.max(e.hit.vec, hit.vec)
			e.hit.fts = math.max(e.hit.fts, hit.fts)
			e.hit.phrase = e.hit.phrase || hit.phrase
			if hit.has_explain {
				e.hit.has_explain = true
				mut d := e.hit.explain
				inc := hit.explain
				d.bm25_raw = math.max(d.bm25_raw, inc.bm25_raw)
				d.bm25_points = math.max(d.bm25_points, inc.bm25_points)
				d.and_bonus = math.max(d.and_bonus, inc.and_bonus)
				d.coverage = math.max(d.coverage, inc.coverage)
				d.coverage_multiplier = math.max(d.coverage_multiplier, inc.coverage_multiplier)
				d.filename_bonus = math.max(d.filename_bonus, inc.filename_bonus)
				d.phrase_bonus = math.max(d.phrase_bonus, inc.phrase_bonus)
				d.dense_vector_sim = math.max(d.dense_vector_sim, inc.dense_vector_sim)
				for ch in inc.channels {
					if ch !in d.channels {
						d.channels << ch
					}
				}
				e.hit.explain = d
			}
			fused[hit.path] = e
		}
	}

	mut results := []domain.SearchHit{cap: fused.len}
	for _, entry in fused {
		mut h := entry.hit
		// Reject weak vector-only hallucinations when nothing actually matched lexically.
		has_lex := h.fts > 0.0 || h.phrase || (h.has_explain && h.explain.filename_bonus > 0.0)
		if !has_lex {
			is_clip := h.has_explain && 'vector:clip' in h.explain.channels
			floor := if is_clip { 0.30 } else { 0.45 }
			vec_sim := if h.has_explain { math.max(h.vec, h.explain.dense_vector_sim) } else { h.vec }
			if vec_sim < floor {
				continue
			}
		}
		h.score = domain.round2(entry.rrf * 10_000.0)
		if h.has_explain {
			h.explain.rrf_score = domain.round3(entry.rrf * 1000.0) / 1000.0
			h.explain.final_score = h.score
		}
		results << h
	}
	results.sort(a.score > b.score)
	lim := if limit > 0 { limit } else { 1 }
	return if results.len > lim { results[..lim].clone() } else { results }
}

pub fn populate_hit_previews(mut hits []domain.SearchHit, cfg &config.AppConfig) {
	note_bin := cfg.settings.indexing.notes.binary
	for mut hit in hits {
		if hit.preview.len == 0 && !hit.is_dir && (hit.page > 0
			|| fs.is_note_document_path(hit.path) || fs.is_office_document_path(hit.path)) {
			if prev := fs.render_document_preview(hit.path, hit.page, cfg.state_dir, note_bin) {
				hit.preview = prev
			}
		}
	}
}
