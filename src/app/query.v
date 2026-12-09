module app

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
		if hit.has_explain {
			line += '\t${domain.format_score_explanation(&hit.explain)}'
		} else {
			line += '\tscore=${hit.score:.2f}'
		}
	}
	return line
}

pub fn (s &QueryService) search_image(image_path string, limit int) ![]domain.SearchHit {
	vec := s.ml.embed_image(image_path)!
	lim := if limit > 0 { limit } else { 1 }
	return s.repo.semantic_search(vec, ml.clip_model_id, 'clip', lim)
}

pub fn (s &QueryService) search_parsed(parsed &domain.ParsedQuery, limit int, mode string, semantic bool) ![]domain.SearchHit {
	text := parsed.text.trim_space()
	has_filters := parsed.has_filters()
	target_limit := if limit > 0 { limit } else { 1 }
	fetch_limit := if has_filters {
		fl := target_limit * 6
		if fl < 120 { 120 } else { fl }
	} else {
		target_limit
	}

	if text.runes().len < 2 {
		if !has_filters {
			return []domain.SearchHit{}
		}
		recent_lim := if fetch_limit > 200 { fetch_limit } else { 200 }
		mut recent := s.repo.list_recent_files(recent_lim)!
		recent = recent.filter(parsed.matches_file(it.path, it.source, it.mtime))
		if recent.len > target_limit {
			recent = recent[..target_limit].clone()
		}
		return recent
	}

	mut hits := []domain.SearchHit{}
	if !semantic || mode == 'files' {
		hits = s.repo.search(text, fetch_limit, mode)!
	} else {
		lex_lim := if fetch_limit * 3 > 30 { fetch_limit * 3 } else { 30 }
		lexical := s.repo.search(text, lex_lim, mode)!
		mut channels := [lexical]

		vec_lim := if fetch_limit * 5 > 50 { fetch_limit * 5 } else { 50 }
		if vec := s.ml.embed_document(text) {
			if vec_hits := s.repo.semantic_search(vec, ml.text_model_id, 'text', vec_lim) {
				channels << vec_hits
			}
		} else {
			eprintln('dsearch: text embeddings unavailable: ${err}')
		}

		if parsed.allows_images() {
			if cvec := s.ml.embed_clip_text(text) {
				if clip_hits := s.repo.semantic_search(cvec, ml.clip_model_id, 'clip', vec_lim) {
					channels << clip_hits
				}
			} else {
				eprintln('dsearch: CLIP text encoder unavailable: ${err}')
			}
		}

		hits = reciprocal_rank_fusion(channels, fetch_limit)
	}

	if has_filters {
		hits = hits.filter(parsed.matches_file(it.path, it.source, it.mtime))
	}
	if hits.len > target_limit {
		hits = hits[..target_limit].clone()
	}
	return hits
}

struct FusedEntry {
mut:
	hit domain.SearchHit
	rrf f64
}

pub fn reciprocal_rank_fusion(channels [][]domain.SearchHit, limit int) []domain.SearchHit {
	k := 60.0
	mut fused := map[string]FusedEntry{}

	for channel in channels {
		for rank, hit in channel {
			mut contrib := 1.0 / (k + f64(rank) + 1.0)
			if hit.phrase {
				contrib += 0.025
			}
			incoming_dense := if hit.has_explain { hit.explain.dense_vector_sim } else { 0.0 }
			if incoming_dense >= 0.65 {
				contrib += (incoming_dense - 0.60) * 0.04
			}

			if hit.path !in fused {
				fused[hit.path] = FusedEntry{
					hit: hit
					rrf: contrib
				}
			} else {
				mut entry := fused[hit.path]
				entry.rrf += contrib
				prefer_sem := incoming_dense >= 0.60 && !entry.hit.phrase
					&& (entry.hit.coverage < 0.70 || entry.hit.snippet.len == 0)
				if (entry.hit.snippet.len == 0 || prefer_sem) && hit.snippet.len > 0 {
					entry.hit.snippet = hit.snippet
				}
				if entry.hit.preview.len == 0 && hit.preview.len > 0 {
					entry.hit.preview = hit.preview
				}
				if (entry.hit.page == 0 || prefer_sem) && hit.page > 0 {
					entry.hit.page = hit.page
				}
				if entry.hit.line == 0 && hit.line > 0 {
					entry.hit.line = hit.line
				}
				if entry.hit.mtime == 0 {
					entry.hit.mtime = hit.mtime
				}
				if entry.hit.size == 0 {
					entry.hit.size = hit.size
				}
				if hit.vec > entry.hit.vec {
					entry.hit.vec = hit.vec
				}
				if hit.fts > entry.hit.fts {
					entry.hit.fts = hit.fts
				}
				entry.hit.phrase = entry.hit.phrase || hit.phrase

				if hit.has_explain {
					entry.hit.has_explain = true
					mut dst := entry.hit.explain
					inc := hit.explain
					if inc.tfidf_cosine > dst.tfidf_cosine {
						dst.tfidf_cosine = inc.tfidf_cosine
					}
					if inc.tfidf_points > dst.tfidf_points {
						dst.tfidf_points = inc.tfidf_points
					}
					if inc.bm25_raw > dst.bm25_raw {
						dst.bm25_raw = inc.bm25_raw
					}
					if inc.bm25_points > dst.bm25_points {
						dst.bm25_points = inc.bm25_points
					}
					if inc.and_bonus > dst.and_bonus {
						dst.and_bonus = inc.and_bonus
					}
					if inc.coverage > dst.coverage {
						dst.coverage = inc.coverage
					}
					if inc.coverage_multiplier > dst.coverage_multiplier {
						dst.coverage_multiplier = inc.coverage_multiplier
					}
					if inc.filename_bonus > dst.filename_bonus {
						dst.filename_bonus = inc.filename_bonus
					}
					if inc.phrase_bonus > dst.phrase_bonus {
						dst.phrase_bonus = inc.phrase_bonus
					}
					if inc.dense_vector_sim > dst.dense_vector_sim {
						dst.dense_vector_sim = inc.dense_vector_sim
					}
					for ch in inc.channels {
						if ch !in dst.channels {
							dst.channels << ch
						}
					}
					entry.hit.explain = dst
				}
				fused[hit.path] = entry
			}
		}
	}

	mut results := []domain.SearchHit{cap: fused.len}
	for _, entry in fused {
		mut h := entry.hit
		final_score := domain.round2(entry.rrf * 10_000.0)
		h.score = final_score
		if h.has_explain {
			h.explain.rrf_score = domain.round3(entry.rrf * 1000.0) / 1000.0
			h.explain.final_score = final_score
		}
		results << h
	}
	results.sort(a.score > b.score)
	lim := if limit > 0 { limit } else { 1 }
	if results.len > lim {
		results = results[..lim].clone()
	}
	return results
}

pub fn populate_hit_previews(mut hits []domain.SearchHit, cfg &config.AppConfig) {
	note_bin := cfg.settings.indexing.notes.binary
	for mut hit in hits {
		if hit.preview.len == 0 && !hit.is_dir {
			if hit.page > 0 || fs.is_note_document_path(hit.path)
				|| fs.is_office_document_path(hit.path) {
				if prev := fs.render_document_preview(hit.path, hit.page, cfg.state_dir, note_bin) {
					hit.preview = prev
				}
			}
		}
	}
}
