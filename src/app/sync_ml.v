module app

import os
import strings
import time
import domain
import fs
import ml
import store

struct PendingEmbedDoc {
	path   string
	chunks []ml.ChunkInput
	hash   string
}

fn (s &SyncService) embed_text(path string, chunks []ml.ChunkInput, hash string) {
	if chunks.len == 0 {
		return
	}
	h := if hash.len > 0 { hash } else { fs.hash_file_blake3(path) or { return } }
	if vecs := s.ml.embed_document_chunks(chunks) {
		s.repo.replace_text_embeddings(path, ml.text_model_id, 'text', vecs, h) or {}
	} else {
		eprintln('dsearch: document embedding failed for ${path}: ${err}')
	}
}

// Batch chunks across multiple documents into a single ONNX batch call and a single SQLite transaction.
fn (s &SyncService) embed_text_batch(docs []PendingEmbedDoc) {
	if docs.len == 0 {
		return
	}
	if docs.len == 1 {
		s.embed_text(docs[0].path, docs[0].chunks, docs[0].hash)
		return
	}
	mut flat := []ml.ChunkInput{}
	mut doc_indices := []int{}
	mut doc_hashes := []string{cap: docs.len}
	for di, d in docs {
		h := if d.hash.len > 0 { d.hash } else { fs.hash_file_blake3(d.path) or { '' } }
		doc_hashes << h
		if h.len == 0 {
			continue
		}
		for ch in d.chunks {
			trimmed := ch.text.trim_space()
			if trimmed.len == 0 {
				continue
			}
			flat << ml.ChunkInput{
				page_no: ch.page_no
				text:    trimmed
			}
			doc_indices << di
		}
	}
	if flat.len == 0 {
		return
	}
	vecs := s.ml.embed_document_chunks(flat) or {
		// Fall back per-document so one bad chunk doesn't fail the batch.
		for d in docs {
			s.embed_text(d.path, d.chunks, d.hash)
		}
		return
	}
	if vecs.len != flat.len {
		for d in docs {
			s.embed_text(d.path, d.chunks, d.hash)
		}
		return
	}
	mut grouped := [][]domain.EmbeddedChunk{len: docs.len}
	for i, v in vecs {
		di := doc_indices[i]
		grouped[di] << domain.EmbeddedChunk{
			chunk_index: i64(grouped[di].len)
			page_no:     v.page_no
			snippet:     v.snippet
			vector:      v.vector
		}
	}
	mut batch_docs := []store.BatchEmbeddingDoc{cap: docs.len}
	for di, d in docs {
		if grouped[di].len > 0 && doc_hashes[di].len > 0 {
			batch_docs << store.BatchEmbeddingDoc{
				path:   d.path
				chunks: grouped[di]
				hash:   doc_hashes[di]
			}
		}
	}
	if batch_docs.len > 0 {
		s.repo.replace_text_embeddings_batch(ml.text_model_id, 'text', batch_docs) or {
			eprintln('dsearch: batch embedding store failed: ${err}')
		}
	}
}

fn (s &SyncService) embed_clip_vec(path string, hash string) []f32 {
	h := if hash.len > 0 { hash } else { fs.hash_file_blake3(path) or { return [] } }
	if cvec := s.ml.embed_image(path) {
		s.repo.upsert_embedding(path, ml.clip_model_id, 'clip', cvec, h) or {}
		return cvec
	}
	return []
}

// Extract embedded images from a PDF page, OCR diagram labels, and store CLIP vectors with surrounding page context.
fn (s &SyncService) index_pdf_page_images(pdf_path string, page_no int, page_text string, hash string, emb_enabled bool, mut img_count &int) string {
	imgs := fs.extract_pdf_page_images(pdf_path, page_no, s.cfg.state_dir)
	if imgs.len == 0 {
		return page_text
	}
	mut updated_text := page_text
	context_snip := domain.take_runes(domain.collapse_whitespace(page_text), 240)
	mut per_page := 0
	for img_path in imgs {
		defer {
			os.rm(img_path) or {}
		}
		if per_page >= 2 || *img_count >= 12 {
			continue
		}
		if s.cfg.settings.indexing.images.ocr {
			if boxes := s.ml.ocr_boxes(img_path, false) {
				fig_txt := domain.format_markdown(boxes).trim_space()
				if fig_txt.len > 0 {
					updated_text = '${updated_text}\n[Figure] ${fig_txt}'
				}
			}
		}
		if emb_enabled {
			if cvec := s.ml.embed_image(img_path) {
				cid := i64(page_no) * 100 + i64(per_page)
				s.repo.upsert_embedding_chunk(pdf_path, ml.clip_model_id, 'clip', cid, page_no,
					context_snip, cvec, hash) or {}
			}
		}
		per_page++
		unsafe {
			(*img_count)++
		}
	}
	if imgs.len > 0 {
		os.rmdir_all(os.dir(imgs[0])) or {}
	}
	return updated_text
}

// Strict ordered image pipeline: 1. OCR -> 2. EXIF/XMP/PNG Metadata -> 3. CLIP + Zero-Shot Tags -> 4. Optional Captioner.
fn (s &SyncService) process_single_image(entry &domain.FileEntry, hash string, emb_enabled bool, prev_ic ?domain.CachedImage, clip_tags_opt ?ml.ClipTagIndex) ! {
	p_str := entry.path
	img_cfg := s.cfg.settings.indexing.images
	mut ic := if p := prev_ic {
		p
	} else {
		domain.CachedImage{
			path:  p_str
			mtime: entry.mtime
			size:  entry.size
		}
	}
	ic.mtime = entry.mtime
	ic.size = entry.size

	// 1. OCR first
	if img_cfg.ocr {
		s.repo.ensure_model_job(p_str, 'image_ocr')!
		if s.repo.claim_model_job(p_str, 'image_ocr')! {
			if boxes := s.ml.ocr_boxes(p_str, false) {
				ic.ocr_text = domain.format_markdown(boxes)
				s.repo.complete_model_job(p_str, 'image_ocr')!
			} else {
				s.repo.fail_model_job(p_str, 'image_ocr')!
			}
		}
	} else {
		s.repo.complete_model_job(p_str, 'image_ocr') or {}
	}

	// 2. EXIF / XMP / PNG Metadata second (<0.1ms pure V)
	ic.meta_text = fs.extract_image_metadata(p_str)

	// 3. CLIP visual embedding + zero-shot concept/landmark tags (<0.2ms extra)
	if emb_enabled {
		cvec := s.embed_clip_vec(p_str, hash)
		if img_cfg.clip_tags && cvec.len > 0 {
			if tag_idx := clip_tags_opt {
				tags := ml.classify_clip_tags(cvec, &tag_idx, 3)
				if tags.len > 0 {
					ic.tags_text = tags.join(', ')
				}
			}
		}
	}

	// 4. Optional lightweight ONNX captioner (skipped when OCR already has dense text like screenshots)
	if img_cfg.caption && ic.ocr_text.trim_space().runes().len < 80 {
		if cap := s.ml.caption_image(p_str) {
			if cap.len > 0 {
				ic.caption_text = cap
			}
		}
	}

	body := domain.format_image_body(&ic)
	s.repo.upsert_image_cache(&ic)!
	mut doc_entry := *entry
	doc_entry.entry_kind = 'image'
	s.repo.upsert_document(&doc_entry, os.base(p_str), body, body.len > 0, hash)!
	if emb_enabled && body.len > 0 {
		s.embed_text(p_str, ml.chunk_plain_text(body), hash)
	}
}

fn (s &SyncService) sync_image_entry(entry &domain.FileEntry, title string, current_hash string, file_changed bool, content_changed bool, spawn_images bool, allow_heavy_ml bool, emb_enabled bool, img_meta map[string]store.ImageCacheMeta, in_existing bool, mut pending_images &int) !bool {
	p_str := entry.path
	// Direct `dsearch index` / `dsearch reindex` (force_ml) processes images inline immediately!
	if s.force_ml && allow_heavy_ml && (file_changed || content_changed) {
		tag_idx := if s.cfg.settings.indexing.images.clip_tags && emb_enabled {
			ml.load_or_build_clip_tags(s.ml, s.cfg.state_dir)
		} else {
			none
		}
		prev := if p_str in img_meta { s.repo.load_image_cache_entry(p_str) } else { none }
		s.process_single_image(entry, current_hash, emb_enabled, prev, tag_idx)!
		return true
	}
	if im := img_meta[p_str] {
		if im.mtime == entry.mtime && im.size == entry.size {
			if !content_changed {
				return false
			}
			if !file_changed && spawn_images {
				unsafe { (*pending_images)++ }
				return false
			}
			if ic := s.repo.load_image_cache_entry(p_str) {
				body := domain.format_image_body(&ic)
				mut doc_entry := *entry
				doc_entry.entry_kind = 'image'
				s.repo.upsert_document(&doc_entry, title, body, body.len > 0, current_hash)!
				if allow_heavy_ml && emb_enabled && !spawn_images {
					if body.len > 0 {
						s.embed_text(p_str, ml.chunk_plain_text(body), current_hash)
					}
					s.embed_clip_vec(p_str, current_hash)
				}
				unsafe { (*pending_images)++ }
				return true
			}
		}
	}
	unsafe { (*pending_images)++ }
	if !content_changed || (!file_changed && spawn_images && in_existing) {
		return false
	}
	mut doc_entry := *entry
	doc_entry.entry_kind = 'image'
	// Even before heavy ML runs, index fast EXIF/PNG metadata immediately!
	meta := fs.extract_image_metadata(p_str)
	body := if meta.len > 0 { '[Meta] ${meta}' } else { '' }
	s.repo.upsert_document(&doc_entry, title, body, body.len > 0, current_hash)!
	return true
}

pub fn (mut s SyncService) sync_images(limit int) !int {
	if !s.cfg.settings.indexing.images.enabled || s.heavy_ml_guard().paused {
		return 0
	}
	apply_background_priority(s.cfg.settings.resources.nice_level, s.cfg.settings.resources.ionice_idle)
	entries := s.scanner.scan(s.cfg.settings.search.scan_max_depth, s.cfg.settings.search.scan_max_results)
	img_cached := s.repo.load_image_cache()!
	pending_img_jobs := s.repo.load_pending_job_paths('image_ocr')!
	failed_img_jobs := s.repo.load_failed_job_paths('image_ocr')!
	emb_enabled := s.cfg.settings.indexing.embeddings_enabled
	text_emb := if emb_enabled { s.repo.load_embedded_paths(ml.text_model_id, 'text')! } else { map[string]bool{} }
	clip_emb := if emb_enabled { s.repo.load_embedded_paths(ml.clip_model_id, 'clip')! } else { map[string]bool{} }
	tag_idx := if s.cfg.settings.indexing.images.clip_tags && emb_enabled {
		ml.load_or_build_clip_tags(s.ml, s.cfg.state_dir)
	} else {
		none
	}

	s.last_hb_ms = time.now().unix_milli()
	mut seen_images := map[string]bool{}
	mut processed := 0
	mut stopped_early := false
	for entry in entries {
		if !daemon_is_running() || (limit > 0 && processed >= limit) || s.heavy_ml_guard().paused {
			stopped_early = true
			break
		}
		s.maybe_heartbeat()
		if entry.is_dir || !s.extractor.is_indexable_image(entry.path, entry.size) {
			continue
		}
		p_str := entry.path
		seen_images[p_str] = true
		clip_miss := emb_enabled && !clip_emb[p_str]
		if ic := img_cached[p_str] {
			body_len := domain.format_image_body(&ic).len
			if ic.mtime == entry.mtime && ic.size == entry.size {
				if failed_img_jobs[p_str] {
					continue
				}
				if !clip_miss && (body_len == 0 || text_emb[p_str]) {
					if pending_img_jobs[p_str] {
						s.repo.complete_model_job(p_str, 'image_ocr') or {}
					}
					continue
				}
			}
		} else if failed_img_jobs[p_str] {
			continue
		}
		hash := fs.hash_file_blake3(p_str) or { '' }
		prev := if p_str in img_cached { ?domain.CachedImage(img_cached[p_str]) } else { none }
		s.process_single_image(&entry, hash, emb_enabled, prev, tag_idx)!
		processed++
	}
	if !stopped_early {
		for jp, _ in pending_img_jobs {
			if !seen_images[jp] {
				s.repo.delete_model_job(jp, 'image_ocr') or {}
			}
		}
	}
	s.ml.force_unload_all()
	trim_process_heap()
	if processed > 0 {
		bump_revision(s.cfg.rev_file)
	}
	return processed
}

pub fn write_compat_files(cache_txt string, rev_file string, entries []domain.FileEntry) ! {
	mut sb := strings.new_builder(entries.len * 48)
	for e in entries {
		sb.write_string(e.path)
		if e.is_dir {
			sb.write_u8(`/`)
		}
		sb.write_u8(`\n`)
	}
	tmp := '${cache_txt}.tmp'
	os.write_file(tmp, sb.str())!
	os.mv(tmp, cache_txt)!
	bump_revision(rev_file)
}

pub fn bump_revision(rev_file string) {
	tmp := '${rev_file}.tmp'
	os.write_file(tmp, '${time.now().unix_milli()}\n') or { return }
	os.mv(tmp, rev_file) or {}
}
