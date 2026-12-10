module app

import os
import strings
import time
import config
import store
import domain
import fs
import ml

pub struct SyncService {
pub:
	cfg       &config.AppConfig
	repo      &store.SqliteIndexRepository
	scanner   &fs.WalkDirScanner
	extractor &fs.CompositeTextExtractor
	ml        &ml.MlEngine
mut:
	temp_ocr_seq u64
}

pub fn (s &SyncService) unload_idle_models() int {
	n := s.ml.unload_idle()
	if n > 0 {
		trim_process_heap()
	}
	return n
}

pub fn (s &SyncService) heavy_ml_guard() ResourceGuardStatus {
	return evaluate_heavy_ml_pause(&s.cfg.settings.resources, s.cfg.state_dir)
}

pub fn (mut s SyncService) sync(spawn_images bool) !domain.SyncSummary {
	return s.sync_with_options(spawn_images, true)
}

pub fn (mut s SyncService) sync_fast(spawn_images bool) !domain.SyncSummary {
	return s.sync_with_options(spawn_images, false)
}

fn (mut s SyncService) sync_with_options(spawn_images bool, verify_unchanged_hashes bool) !domain.SyncSummary {
	started := time.now()
	os.mkdir_all(s.cfg.state_dir)!
	entries := s.scanner.scan(s.cfg.settings.search.scan_max_depth, s.cfg.settings.search.scan_max_results)

	mut existing := s.repo.load_file_records()!
	mut content_hashes := s.repo.load_content_hashes()!
	mut img_cached := s.repo.load_image_cache_meta()!
	doc_has_body := s.repo.load_doc_has_body()!
	text_embedded := if s.cfg.embeddings_enabled {
		s.repo.load_embedded_paths(ml.text_model_id, 'text')!
	} else {
		map[string]bool{}
	}
	clip_embedded := if s.cfg.embeddings_enabled {
		s.repo.load_embedded_paths(ml.clip_model_id, 'clip')!
	} else {
		map[string]bool{}
	}

	mut current_paths := map[string]bool{}
	for e in entries {
		current_paths[e.path] = true
	}

	// Phase 1: Inode move recovery
	mut moved := 0
	for entry in entries {
		if entry.path in existing || entry.ino == 0 {
			continue
		}
		old_path := s.repo.find_by_inode(entry.dev, entry.ino)!
		if old_path.len > 0 {
			if old_path != entry.path && !current_paths[old_path] {
				if (s.repo.rename_path(old_path, entry.path, entry.is_dir)!) > 0 {
					existing.delete(old_path)
					if old_path in img_cached {
						mut ic := img_cached[old_path]
						img_cached.delete(old_path)
						ic.path = entry.path
						img_cached[entry.path] = ic
					}
					moved++
				}
			}
		}
	}

	// Phase 2: Purge genuinely deleted paths
	mut removed_paths := []string{}
	for p, _ in existing {
		if !current_paths[p] {
			removed_paths << p
		}
	}
	removed := removed_paths.len
	if removed > 0 {
		s.repo.remove_paths(removed_paths)!
	}

	// Phase 3: Index new or modified entries
	mut updated := 0
	mut pending_images := 0
	ml_guard := s.heavy_ml_guard()
	allow_heavy_ml := !ml_guard.paused
	mut last_hb_ms := time.now().unix_milli()

	for entry in entries {
		if !daemon_is_running() {
			break
		}
		now_hb := time.now().unix_milli()
		if now_hb - last_hb_ms >= 5_000 {
			g := s.heavy_ml_guard()
			touch_daemon_heartbeat(s.cfg.daemon_state_path, g.paused, g.reason)
			last_hb_ms = now_hb
		}
		p_str := entry.path
		mut metadata_changed := true
		if prev := existing[p_str] {
			if prev.mtime == entry.mtime && prev.size == entry.size {
				metadata_changed = false
			} else if prev.size == entry.size && prev.mtime % 1_000_000_000 == 0
				&& prev.mtime / 1_000_000_000 == entry.mtime / 1_000_000_000 {
				// Heal legacy whole-second truncated mtimes without triggering re-indexing.
				s.repo.touch_file_mtime(p_str, entry.mtime) or {}
				metadata_changed = false
			} else {
				metadata_changed = true
			}
		}
		is_img := !entry.is_dir && s.extractor.is_indexable_image(p_str, entry.size)
		is_pdf := !entry.is_dir && domain.file_ext_lower(p_str) == 'pdf'
		is_note := !entry.is_dir && s.cfg.settings.indexing.notes.enabled
			&& s.cfg.settings.indexing.notes.matches_path(p_str)
		is_paged_doc := (is_pdf && s.cfg.settings.indexing.pdf.enabled) || is_note
		is_indexable := is_img || is_paged_doc || s.extractor.is_extractable_text(p_str, entry.size)

		needs_hash := !entry.is_dir && (metadata_changed || p_str !in content_hashes
			|| (verify_unchanged_hashes && is_indexable))
		mut current_hash := if needs_hash {
			fs.hash_file_blake3(p_str) or { '' }
		} else {
			content_hashes[p_str] or { '' }
		}
		hash_changed := current_hash.len > 0 && (content_hashes[p_str] or { '' }) != current_hash
		file_changed := metadata_changed || hash_changed

		mut embedding_missing := false
		if s.cfg.embeddings_enabled && !entry.is_dir {
			if is_img {
				clip_miss := !clip_embedded[p_str]
				mut txt_avail := false
				if ic := img_cached[p_str] {
					txt_avail = ic.has_text
				}
				embedding_missing = clip_miss || (txt_avail && !text_embedded[p_str])
			} else if !is_paged_doc {
				embedding_missing = doc_has_body[p_str] && !text_embedded[p_str]
			}
		}
		content_changed := file_changed || embedding_missing

		if !entry.is_dir && content_changed {
			if file_changed && is_paged_doc && entry.size > 0 {
				s.repo.enqueue_model_job(p_str, 'pdf_pages')!
			} else if file_changed && is_img {
				s.repo.enqueue_model_job(p_str, 'image_ocr')!
			}
			if (!is_paged_doc || entry.size == 0) && current_hash.len > 0 {
				s.repo.upsert_content_hash(p_str, current_hash, entry.size, entry.mtime)!
				content_hashes[p_str] = current_hash
			}
		}

		title := os.base(p_str)
		if is_img {
			if ic_meta := img_cached[p_str] {
				if ic_meta.mtime == entry.mtime && ic_meta.size == entry.size {
					if !content_changed {
						continue
					}
					if !file_changed && spawn_images {
						pending_images++
						continue
					}
					if ic := s.repo.load_image_cache_entry(p_str) {
						body := domain.compose_image_body(ic.caption_text, ic.ocr_text)
						terms := domain.extract_doc_terms(title, ic.ocr_text, ic.caption_text)
						s.repo.upsert_document(&entry, title, body, body.len > 0, terms)!
						if allow_heavy_ml && s.cfg.embeddings_enabled && !spawn_images {
							if body.trim_space().len > 0 && current_hash.len > 0 {
								chunks := ml.chunk_plain_text(body)
								if vecs := s.ml.embed_document_chunks(chunks) {
									s.repo.replace_text_embeddings(p_str, ml.text_model_id, 'text',
										vecs, current_hash)!
								}
							}
							if current_hash.len > 0 {
								if cvec := s.ml.embed_image(p_str) {
									s.repo.upsert_embedding(p_str, ml.clip_model_id, 'clip', cvec,
										current_hash)!
								}
							}
						}
					}
					pending_images++
					updated++
					continue
				}
			}
			pending_images++
			if !content_changed || (!file_changed && spawn_images && p_str in existing) {
				continue
			}
			terms := domain.extract_doc_terms(title, '', '')
			s.repo.upsert_document(&entry, title, '', false, terms)!
			updated++
		} else {
			if !content_changed {
				continue
			}
			mut paged_texts := []fs.ExtractedPage{}
			mut has_paged := false
			mut body := ''

			if entry.is_dir {
				body = ''
			} else if is_paged_doc && entry.size > 0 {
				if !(s.repo.claim_model_job(p_str, 'pdf_pages')!) {
					continue
				}
				pdf_started := time.now()
				note_bin := s.cfg.settings.indexing.notes.binary
				pages := if is_note {
					fs.extract_note_pages_with_bin(p_str, note_bin, s.cfg.settings.indexing.notes.page_limit)
				} else {
					fs.extract_pdf_pages(p_str, s.cfg.pdf_page_limit)
				}
				if current_hash.len == 0 {
					current_hash = fs.hash_file_blake3(p_str) or { '' }
				}
				is_svgz := domain.file_ext_lower(p_str) == 'svgz'
				if is_note && is_svgz && pages.len == 0 {
					s.repo.complete_model_job(p_str, 'pdf_pages')!
					if current_hash.len > 0 {
						s.repo.upsert_content_hash(p_str, current_hash, entry.size, entry.mtime)!
						content_hashes[p_str] = current_hash
					}
					body = ''
				} else {
					mut indexed := []fs.ExtractedPage{cap: pages.len}
					mut extraction_failed := false
					for pg in pages {
						if !daemon_is_running() {
							extraction_failed = true
							break
						}
						now_pg := time.now().unix_milli()
						if now_pg - last_hb_ms >= 5_000 {
							g := s.heavy_ml_guard()
							touch_daemon_heartbeat(s.cfg.daemon_state_path, g.paused, g.reason)
							last_hb_ms = now_pg
						}
						mut page_text := pg.body
						mut cached_preview := pg.preview
						ocr_enabled := if is_note {
							s.cfg.settings.indexing.notes.ocr_pages
						} else {
							s.cfg.settings.indexing.pdf.ocr_scanned_pages
						}
						needs_ocr := (is_note || page_text.trim_space().len == 0) && ocr_enabled
						page_allow_ml := allow_heavy_ml && !s.heavy_ml_guard().paused
						mut tmp_ocr := ''
						mut ocr_target := ''
						if needs_ocr && page_allow_ml {
							if is_note {
								s.temp_ocr_seq++
								if t := fs.render_note_page_for_ocr_temp(p_str, pg.page_no, note_bin,
									s.temp_ocr_seq) {
									tmp_ocr = t
									ocr_target = t
								}
							} else {
								if r := fs.render_pdf_page(p_str, pg.page_no, s.cfg.state_dir) {
									cached_preview = r
									ocr_target = r
								}
							}
						}
						if ocr_target.len > 0 {
							if boxes := s.ml.ocr_boxes(ocr_target, is_note) {
								mut lines := []string{cap: boxes.len}
								for b in boxes {
									lines << b.text
								}
								joined := lines.join('\n')
								if joined.trim_space().len > 0 {
									if page_text.trim_space().len == 0 {
										page_text = joined
									} else {
										page_text = '${page_text}\n${joined}'
									}
								}
							} else {
								eprintln('dsearch: page OCR failed for ${p_str} p.${pg.page_no}: ${err}')
								extraction_failed = true
							}
							if tmp_ocr.len > 0 {
								os.rm(tmp_ocr) or {}
							}
							time.sleep(100 * time.millisecond)
						} else if needs_ocr && page_text.trim_space().len == 0 {
							if tmp_ocr.len > 0 {
								os.rm(tmp_ocr) or {}
							}
							extraction_failed = true
						}
						indexed << fs.ExtractedPage{
							page_no: pg.page_no
							body: page_text
							preview: cached_preview
						}
					}
					if extraction_failed || indexed.len == 0 {
						s.repo.fail_model_job(p_str, 'pdf_pages')!
						s.repo.record_worker_metric('pdf_index_failed', u64(time.since(pdf_started).milliseconds()),
							current_rss_bytes(), indexed.len)!
						if !(s.repo.model_job_pending(p_str, 'pdf_pages')!) {
							terms := domain.extract_doc_terms(title, '', '')
							s.repo.upsert_document(&entry, title, '', false, terms)!
							if current_hash.len > 0 {
								s.repo.upsert_content_hash(p_str, current_hash, entry.size, entry.mtime)!
								content_hashes[p_str] = current_hash
							}
						}
						continue
					}
					s.repo.replace_pdf_pages(p_str, indexed, current_hash)!
					s.repo.upsert_content_hash(p_str, current_hash, entry.size, entry.mtime)!
					s.repo.complete_model_job(p_str, 'pdf_pages')!
					s.repo.record_worker_metric(if is_note { 'note_index' } else { 'pdf_index' },
						u64(time.since(pdf_started).milliseconds()), current_rss_bytes(), indexed.len)!
					content_hashes[p_str] = current_hash
					paged_texts = indexed.clone()
					has_paged = true
					mut parts := []string{cap: indexed.len}
					for pg in indexed {
						parts << '[Page ${pg.page_no}] ${pg.body}'
					}
					body = parts.join('\n')
				}
			} else {
				body = s.extractor.extract_text(p_str, entry.size)
			}

			has_body := body.trim_space().len > 0
			terms := domain.extract_doc_terms(title, body, '')
			s.repo.upsert_document(&entry, title, body, has_body, terms)!

			if allow_heavy_ml && s.cfg.embeddings_enabled && has_body {
				chunks := if has_paged {
					ml.chunk_paged_text(paged_texts)
				} else {
					ml.chunk_plain_text(body)
				}
				if chunks.len > 0 {
					if vecs := s.ml.embed_document_chunks(chunks) {
						h := if current_hash.len > 0 {
							current_hash
						} else {
							fs.hash_file_blake3(p_str) or { '' }
						}
						if h.len > 0 {
							s.repo.replace_text_embeddings(p_str, ml.text_model_id, 'text', vecs, h)!
						}
					} else {
						eprintln('dsearch: document embedding failed for ${p_str}: ${err}')
					}
				}
				if has_paged {
					s.ml.force_unload_ocr()
					trim_process_heap()
				}
			}
			updated++
		}
	}

	s.repo.rebuild_sparse_index_if_needed(updated > 0 || moved > 0 || removed > 0)!
	if updated > 0 || moved > 0 || removed > 0 {
		s.repo.record_worker_metric('document_sync', u64(time.since(started).milliseconds()),
			current_rss_bytes(), updated)!
	}

	write_compat_files(s.cfg.cache_txt, s.cfg.rev_file, entries)!
	s.ml.force_unload_all()
	trim_process_heap()

	return domain.SyncSummary{
		total: entries.len
		updated: updated
		moved: moved
		removed: removed
		pending_images: pending_images
		image_worker_started: false
	}
}

pub fn (s &SyncService) sync_images(limit int) !int {
	if !s.cfg.settings.indexing.images.enabled {
		return 0
	}
	guard := s.heavy_ml_guard()
	if guard.paused {
		return 0
	}
	apply_background_priority(s.cfg.settings.resources.nice_level, s.cfg.settings.resources.ionice_idle)
	entries := s.scanner.scan(s.cfg.settings.search.scan_max_depth, s.cfg.settings.search.scan_max_results)
	img_cached := s.repo.load_image_cache()!
	text_emb := if s.cfg.embeddings_enabled {
		s.repo.load_embedded_paths(ml.text_model_id, 'text')!
	} else {
		map[string]bool{}
	}
	clip_emb := if s.cfg.embeddings_enabled {
		s.repo.load_embedded_paths(ml.clip_model_id, 'clip')!
	} else {
		map[string]bool{}
	}

	mut processed := 0
	for entry in entries {
		if limit > 0 && processed >= limit {
			break
		}
		if entry.is_dir || !s.extractor.is_indexable_image(entry.path, entry.size) {
			continue
		}
		if s.heavy_ml_guard().paused {
			break
		}
		p_str := entry.path
		clip_miss := s.cfg.embeddings_enabled && !clip_emb[p_str]
		mut need_ocr := false
		mut prev_ocr := ''
		mut prev_cap := ''
		if ic := img_cached[p_str] {
			prev_ocr = ic.ocr_text
			prev_cap = ic.caption_text
			if ic.mtime != entry.mtime || ic.size != entry.size {
				need_ocr = s.cfg.settings.indexing.images.ocr
			} else if !clip_miss && (domain.compose_image_body(prev_cap, prev_ocr).trim_space().len == 0
				|| text_emb[p_str]) {
				continue
			}
		} else {
			need_ocr = s.cfg.settings.indexing.images.ocr
		}

		mut ocr_txt := prev_ocr
		if need_ocr {
			s.repo.enqueue_model_job(p_str, 'image_ocr')!
			if s.repo.claim_model_job(p_str, 'image_ocr')! {
				ocr_map := s.ml.batch_ocr_text([p_str])
				if p_str in ocr_map {
					ocr_txt = ocr_map[p_str]
					s.repo.complete_model_job(p_str, 'image_ocr')!
				} else {
					s.repo.fail_model_job(p_str, 'image_ocr')!
				}
			}
		}

		title := os.base(p_str)
		body := domain.compose_image_body(prev_cap, ocr_txt)
		terms := domain.extract_doc_terms(title, ocr_txt, prev_cap)
		s.repo.upsert_image_cache(&domain.CachedImage{
			path: p_str
			mtime: entry.mtime
			size: entry.size
			ocr_text: ocr_txt
			caption_text: prev_cap
		})!
		s.repo.upsert_document(&entry, title, body, body.len > 0, terms)!

		if s.cfg.embeddings_enabled {
			hash := fs.hash_file_blake3(p_str) or { '' }
			if body.trim_space().len > 0 && hash.len > 0 {
				chunks := ml.chunk_plain_text(body)
				if vecs := s.ml.embed_document_chunks(chunks) {
					s.repo.replace_text_embeddings(p_str, ml.text_model_id, 'text', vecs, hash)!
				}
			}
			if clip_miss && hash.len > 0 {
				if cvec := s.ml.embed_image(p_str) {
					s.repo.upsert_embedding(p_str, ml.clip_model_id, 'clip', cvec, hash)!
				}
			}
		}
		processed++
	}
	s.ml.force_unload_all()
	trim_process_heap()
	if processed > 0 {
		s.repo.rebuild_sparse_index_if_needed(true)!
		bump_revision(s.cfg.rev_file)
	}
	return processed
}

pub fn embed_existing(repo &store.SqliteIndexRepository, extractor &fs.CompositeTextExtractor, engine &ml.MlEngine, cfg &config.AppConfig, limit int) !(int, int, int) {
	mut documents := 0
	mut images := 0
	mut failed := 0
	mut after := ''

	for {
		if evaluate_heavy_ml_pause(&cfg.settings.resources, cfg.state_dir).paused {
			break
		}
		if limit > 0 && documents + images >= limit {
			break
		}
		rem := if limit > 0 {
			r := limit - documents - images
			if r < 32 { r } else { 32 }
		} else {
			32
		}
		batch := repo.load_embedding_batch(after, rem)!
		if batch.len == 0 {
			break
		}
		for item in batch {
			after = item.path
			if repo.has_embedding(item.path, ml.text_model_id, 'text')! {
				continue
			}
			pages := repo.load_pdf_pages_text(item.path)!
			chunks := if pages.len > 0 {
				ml.chunk_paged_text(pages)
			} else {
				ml.chunk_plain_text(item.body)
			}
			if chunks.len == 0 {
				continue
			}
			if vecs := engine.embed_document_chunks(chunks) {
				repo.replace_text_embeddings(item.path, ml.text_model_id, 'text', vecs, item.hash)!
				documents++
			} else {
				eprintln('dsearch: text embedding failed for ${item.path}: ${err}')
				failed++
			}
			if limit > 0 && documents + images >= limit {
				break
			}
		}
		if batch.len < rem {
			break
		}
	}

	engine.force_unload_embeddings()
	trim_process_heap()

	if limit == 0 || documents + images < limit {
		for row in repo.all_indexed_paths()! {
			if row.is_dir || !domain.is_image_extension(row.path) {
				continue
			}
			if limit > 0 && documents + images >= limit {
				break
			}
			if !os.is_file(row.path) {
				continue
			}
			sz := u64(os.file_size(row.path))
			if !extractor.is_indexable_image(row.path, sz)
				|| repo.has_embedding(row.path, ml.clip_model_id, 'clip')! {
				continue
			}
			if evaluate_heavy_ml_pause(&cfg.settings.resources, cfg.state_dir).paused {
				break
			}
			if vec := engine.embed_image(row.path) {
				h := fs.hash_file_blake3(row.path) or { '' }
				repo.upsert_embedding(row.path, ml.clip_model_id, 'clip', vec, h)!
				images++
			} else {
				eprintln('dsearch: image embedding failed for ${row.path}: ${err}')
				failed++
			}
		}
	}
	return documents, images, failed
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

pub fn rewrite_compat_from_db(cache_txt string, rev_file string, repo &store.SqliteIndexRepository) ! {
	rows := repo.all_indexed_paths()!
	mut sb := strings.new_builder(rows.len * 48)
	for r in rows {
		sb.write_string(r.path)
		if r.is_dir {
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
	ts := time.now().unix_milli()
	tmp := '${rev_file}.tmp'
	os.write_file(tmp, '${ts}\n') or { return }
	os.mv(tmp, rev_file) or {}
}
