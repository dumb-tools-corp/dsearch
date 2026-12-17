module app

import os
import time
import config
import store
import domain
import fs
import ml

const doc_upsert_batch_size = 64
const embed_chunk_batch_limit = 32

pub struct SyncService {
pub:
	cfg       &config.AppConfig
	repo      &store.SqliteIndexRepository
	scanner   &fs.WalkDirScanner
	extractor &fs.CompositeTextExtractor
	ml        &ml.MlEngine
	force_ml  bool
	verbose   bool
mut:
	temp_ocr_seq u64
	last_hb_ms   i64
}

pub fn (s &SyncService) heavy_ml_guard() ResourceGuardStatus {
	if s.force_ml {
		return ResourceGuardStatus{}
	}
	return evaluate_heavy_ml_pause(&s.cfg.settings.resources, s.cfg.state_dir)
}

fn (mut s SyncService) maybe_heartbeat() {
	now := time.now().unix_milli()
	if now - s.last_hb_ms >= 5_000 {
		g := s.heavy_ml_guard()
		touch_daemon_heartbeat(s.cfg.daemon_state_path, g.paused, g.reason)
		s.last_hb_ms = now
	}
}

pub fn (mut s SyncService) sync(spawn_images bool) !domain.SyncSummary {
	return s.sync_with_options(spawn_images, true)
}

pub fn (mut s SyncService) sync_fast(spawn_images bool) !domain.SyncSummary {
	return s.sync_with_options(spawn_images, false)
}

pub fn (mut s SyncService) sync_target(target_path string, spawn_images bool) !domain.SyncSummary {
	os.mkdir_all(s.cfg.state_dir)!
	pin := !is_under_roots(target_path, s.cfg.search_roots)
	mut entries := []domain.FileEntry{}
	if os.is_dir(target_path) {
		sc := fs.new_scanner([target_path], s.cfg.settings.search.excluded_directories,
			s.cfg.settings.search.excluded_extensions, s.cfg.settings.search.include_hidden)
		entries = sc.scan(s.cfg.settings.search.scan_max_depth, s.cfg.settings.search.scan_max_results)
	} else if os.is_file(target_path) {
		if st := fs.stat_file_entry(target_path) {
			entries << st
		} else {
			entries << domain.FileEntry{
				path:   target_path
				mtime:  os.file_last_mod_unix(target_path) * 1_000_000_000
				size:   u64(os.file_size(target_path))
				is_dir: false
			}
		}
	}
	if pin {
		for mut e in entries {
			e.pinned = true
		}
	}
	return s.sync_entries(entries, false, false, spawn_images, true)
}

// Targeted incremental sync for a specific set of changed/deleted paths (used by inotify daemon).
pub fn (mut s SyncService) sync_paths(paths []string, spawn_images bool) !domain.SyncSummary {
	apply_background_priority(s.cfg.settings.resources.nice_level, s.cfg.settings.resources.ionice_idle)
	os.mkdir_all(s.cfg.state_dir)!
	mut seen := map[string]bool{}
	mut entries := []domain.FileEntry{}
	mut deleted := []string{}
	for raw in paths {
		p := raw.trim_right('/')
		if p.len == 0 || seen[p] {
			continue
		}
		seen[p] = true
		if entry := fs.stat_file_entry(p) {
			if s.scanner.is_path_excluded(p, entry.is_dir) {
				deleted << p
				continue
			}
			entries << entry
		} else {
			deleted << p
		}
	}
	mut removed_count := 0
	if deleted.len > 0 {
		s.repo.remove_paths(deleted)!
		removed_count = deleted.len
	}
	if entries.len == 0 {
		if removed_count > 0 {
			bump_revision(s.cfg.rev_file)
		}
		return domain.SyncSummary{
			removed: removed_count
		}
	}
	mut summary := s.sync_entries(entries, false, false, spawn_images, false)!
	summary.removed += removed_count
	if removed_count > 0 && summary.updated == 0 && summary.moved == 0 {
		bump_revision(s.cfg.rev_file)
	}
	return summary
}

fn (mut s SyncService) sync_with_options(spawn_images bool, verify_hashes bool) !domain.SyncSummary {
	apply_background_priority(s.cfg.settings.resources.nice_level, s.cfg.settings.resources.ionice_idle)
	os.mkdir_all(s.cfg.state_dir)!
	// Overlap parallel filesystem walking with SQLite metadata loading.
	scan_task := spawn fn (sc &fs.WalkDirScanner, md int, mr int) fs.ScanResult {
		return sc.scan_with_status(md, mr)
	}(s.scanner, s.cfg.settings.search.scan_max_depth, s.cfg.settings.search.scan_max_results)
	emb_enabled := s.cfg.settings.indexing.embeddings_enabled
	mut existing := s.repo.load_file_records()!
	mut img_meta := s.repo.load_image_cache_meta()!
	pending_pdf_jobs := s.repo.load_pending_job_paths('pdf_pages')!
	text_embedded := if emb_enabled { s.repo.load_embedded_paths(ml.text_model_id, 'text')! } else { map[string]bool{} }
	clip_embedded := if emb_enabled { s.repo.load_embedded_paths(ml.clip_model_id, 'clip')! } else { map[string]bool{} }
	scan_res := scan_task.wait()
	if scan_res.truncated {
		eprintln('dsearch: warning: scan hit scan_max_results (${s.cfg.settings.search.scan_max_results}); skipping deletion purge to avoid dropping indexed files')
	}
	return s.sync_entries_loaded(scan_res.entries, true, scan_res.truncated, spawn_images,
		verify_hashes, mut existing, mut img_meta, pending_pdf_jobs, text_embedded, clip_embedded)
}

fn (mut s SyncService) sync_entries(entries []domain.FileEntry, full_sync bool, scan_truncated bool, spawn_images bool, verify_hashes bool) !domain.SyncSummary {
	emb_enabled := s.cfg.settings.indexing.embeddings_enabled
	mut existing := s.repo.load_file_records()!
	mut img_meta := s.repo.load_image_cache_meta()!
	pending_pdf_jobs := s.repo.load_pending_job_paths('pdf_pages')!
	text_embedded := if emb_enabled { s.repo.load_embedded_paths(ml.text_model_id, 'text')! } else { map[string]bool{} }
	clip_embedded := if emb_enabled { s.repo.load_embedded_paths(ml.clip_model_id, 'clip')! } else { map[string]bool{} }
	return s.sync_entries_loaded(entries, full_sync, scan_truncated, spawn_images, verify_hashes, mut
		existing, mut img_meta, pending_pdf_jobs, text_embedded, clip_embedded)
}

fn (s &SyncService) flush_sync_batches(mut doc_batch []store.UpsertDocItem, mut embed_queue []PendingEmbedDoc, mut queued_chunks &int, allow_heavy_ml bool, emb_enabled bool) ! {
	if doc_batch.len > 0 {
		s.repo.upsert_documents_batch(doc_batch)!
		doc_batch.clear()
	}
	if allow_heavy_ml && emb_enabled && embed_queue.len > 0 {
		s.embed_text_batch(embed_queue)
		embed_queue.clear()
		unsafe {
			*queued_chunks = 0
		}
	}
}

fn (mut s SyncService) sync_entries_loaded(entries []domain.FileEntry, full_sync bool, scan_truncated bool, spawn_images bool, verify_hashes bool, mut existing map[string]store.FileRecordMeta, mut img_meta map[string]store.ImageCacheMeta, pending_pdf_jobs map[string]bool, text_embedded map[string]bool, clip_embedded map[string]bool) !domain.SyncSummary {
	emb_enabled := s.cfg.settings.indexing.embeddings_enabled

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
		if old_path.len > 0 && old_path != entry.path && !current_paths[old_path] {
			if (s.repo.rename_path(old_path, entry.path, entry.is_dir)!) > 0 {
				existing.delete(old_path)
				if old_path in img_meta {
					ic := img_meta[old_path]
					img_meta.delete(old_path)
					img_meta[entry.path] = ic
				}
				moved++
			}
		}
	}

	// Phase 2: Purge deleted paths (never purge when scan hit scan_max_results, and never purge pinned live paths!)
	mut removed_paths := []string{}
	if s.verbose {
		finish_sync_progress()
	}
	if full_sync && !scan_truncated {
		mut removed_set := map[string]bool{}
		for p, meta in existing {
			if !current_paths[p] && !(meta.pinned && os.exists(p)) {
				removed_paths << p
				removed_set[p] = true
			}
		}
		for jp in s.repo.load_all_queued_job_paths() or { []string{} } {
			if !current_paths[jp] && !removed_set[jp] {
				is_pinned_alive := if meta := existing[jp] {
					meta.pinned && os.exists(jp)
				} else {
					false
				}
				if !is_pinned_alive {
					removed_paths << jp
					removed_set[jp] = true
				}
			}
		}
		if removed_paths.len > 0 {
			s.repo.remove_paths(removed_paths)!
		}
	}

	// Phase 3: Index new or modified entries using content-based classification
	mut updated, mut pending_images := 0, 0
	allow_heavy_ml := !s.heavy_ml_guard().paused
	s.last_hb_ms = time.now().unix_milli()
	mut doc_batch := []store.UpsertDocItem{cap: doc_upsert_batch_size}
	mut embed_queue := []PendingEmbedDoc{cap: 32}
	mut queued_chunks := 0

	for idx, entry in entries {
		if !daemon_is_running() {
			break
		}
		s.maybe_heartbeat()
		p_str := entry.path
		if s.verbose && (idx == 0 || (idx + 1) % 10 == 0 || idx + 1 == entries.len) {
			print_sync_progress(idx + 1, entries.len, updated, p_str, if entry.is_dir { 'dir' } else { 'scan' },
				'scanning')
		}
		mut metadata_changed := true
		mut prev_hash, mut prev_has_body, mut prev_kind := '', false, ''
		if prev := existing[p_str] {
			prev_hash, prev_has_body, prev_kind = prev.content_hash, prev.has_body, prev.entry_kind
			if prev.mtime == entry.mtime && prev.size == entry.size {
				metadata_changed = false
			} else if prev.size == entry.size && prev.mtime % 1_000_000_000 == 0
				&& prev.mtime / 1_000_000_000 == entry.mtime / 1_000_000_000 {
				s.repo.touch_file_mtime(p_str, entry.mtime) or {}
				metadata_changed = false
			}
		}

		// Fast path: unchanged file with no pending retry or missing embedding needs zero disk I/O.
		if !metadata_changed && !verify_hashes && !pending_pdf_jobs[p_str] {
			if entry.is_dir {
				continue
			}
			if prev_kind == 'image' {
				txt_avail := if ic := img_meta[p_str] { ic.has_ocr } else { false }
				img_emb_miss := emb_enabled && (!clip_embedded[p_str] || (txt_avail && !text_embedded[p_str]))
				if !img_emb_miss && prev_hash.len > 0 {
					continue
				}
			} else {
				doc_emb_miss := emb_enabled && prev_has_body && !text_embedded[p_str]
				if !doc_emb_miss && (prev_hash.len > 0 || !prev_has_body) {
					continue
				}
			}
		}

		kind := if entry.is_dir { fs.FileKind.binary } else { s.extractor.classify(p_str, entry.size) }
		is_img := kind == .image && s.extractor.is_indexable_image(p_str, entry.size)
		is_note := kind == .note
		is_pim := kind in [.calendar, .contact]
		is_paged_doc := (kind == .pdf && s.cfg.settings.indexing.pdf.enabled) || is_note
			|| kind == .zim || is_pim
		is_indexable := is_img || is_paged_doc || kind in [.plain_text, .html, .zip_doc]

		needs_hash := !entry.is_dir && is_indexable
			&& (metadata_changed || prev_hash.len == 0 || verify_hashes)
		mut current_hash := if needs_hash {
			fs.hash_file_blake3(p_str) or { '' }
		} else {
			prev_hash
		}
		file_changed := metadata_changed || (current_hash.len > 0 && prev_hash != current_hash)

		mut emb_missing := false
		if emb_enabled && !entry.is_dir {
			if is_img {
				txt_avail := if ic := img_meta[p_str] { ic.has_ocr } else { false }
				emb_missing = !clip_embedded[p_str] || (txt_avail && !text_embedded[p_str])
			} else {
				emb_missing = prev_has_body && !text_embedded[p_str]
			}
		}
		was_existing := p_str in existing
		if pending_pdf_jobs[p_str] && (entry.is_dir || !is_paged_doc || entry.size == 0) {
			s.repo.delete_model_job(p_str, 'pdf_pages') or {}
		}
		needs_pdf_retry := !entry.is_dir && is_paged_doc && entry.size > 0 && pending_pdf_jobs[p_str]
		content_changed := file_changed || emb_missing || needs_pdf_retry

		if !entry.is_dir && file_changed {
			if is_paged_doc && entry.size > 0 {
				if was_existing {
					s.repo.enqueue_model_job(p_str, 'pdf_pages')!
				} else {
					s.repo.ensure_model_job(p_str, 'pdf_pages')!
				}
			} else if is_img {
				if was_existing {
					s.repo.enqueue_model_job(p_str, 'image_ocr')!
				} else {
					s.repo.ensure_model_job(p_str, 'image_ocr')!
				}
			}
		}

		title := os.base(p_str)
		if is_img {
			s.flush_sync_batches(mut doc_batch, mut embed_queue, mut &queued_chunks, allow_heavy_ml,
				emb_enabled)!
			if s.verbose && content_changed {
				print_sync_progress(idx + 1, entries.len, updated, p_str, 'image', 'indexing')
			}
			if s.sync_image_entry(&entry, title, current_hash, file_changed, content_changed,
				spawn_images, allow_heavy_ml, emb_enabled, img_meta, was_existing, mut pending_images)! {
				updated++
			}
			continue
		}
		if !content_changed {
			continue
		}
		if s.verbose {
			ek := entry_kind_from_file_kind(kind, entry.is_dir, true)
			print_sync_progress(idx + 1, entries.len, updated, p_str, ek, 'indexing')
		}
		if is_paged_doc && !file_changed && !needs_pdf_retry && emb_missing && allow_heavy_ml {
			s.flush_sync_batches(mut doc_batch, mut embed_queue, mut &queued_chunks, allow_heavy_ml,
				emb_enabled)!
			pages := s.repo.load_pdf_pages_text(p_str)!
			if pages.len > 0 {
				s.embed_text(p_str, ml.chunk_paged_text(pages), current_hash)
			}
			continue
		}

		mut paged_texts := []fs.ExtractedPage{}
		mut has_paged := false
		mut body := ''
		mut has_body := false

		if !entry.is_dir && is_paged_doc && entry.size > 0 {
			s.flush_sync_batches(mut doc_batch, mut embed_queue, mut &queued_chunks, allow_heavy_ml,
				emb_enabled)!
			if !(s.repo.claim_model_job(p_str, 'pdf_pages')!) {
				continue
			}
			if current_hash.len == 0 {
				current_hash = fs.hash_file_blake3(p_str) or { '' }
			}
			indexed, ok := s.index_paged_document(p_str, kind, current_hash, allow_heavy_ml, emb_enabled)!
			if !ok {
				s.repo.fail_model_job(p_str, 'pdf_pages')!
				if !(s.repo.model_job_pending(p_str, 'pdf_pages')!) {
					mut failed_entry := entry
					failed_entry.entry_kind = entry_kind_from_file_kind(kind, entry.is_dir, false)
					s.repo.upsert_document(&failed_entry, title, '', false, current_hash)!
				}
				continue
			}
			if indexed.len > 0 {
				s.repo.replace_pdf_pages(p_str, indexed, current_hash)!
			}
			s.repo.complete_model_job(p_str, 'pdf_pages')!
			paged_texts, has_paged = indexed.clone(), true
			has_body = indexed.any(it.body.trim_space().len > 0)
			body = '' // pdf_pages_fts indexes every page once without duplicating in files_fts
		} else if !entry.is_dir && is_indexable {
			body = s.extractor.extract_text(p_str, entry.size)
			has_body = body.trim_space().len > 0
		}

		mut doc_entry := entry
		doc_entry.entry_kind = entry_kind_from_file_kind(kind, entry.is_dir, has_body)
		doc_batch << store.UpsertDocItem{
			entry:        doc_entry
			title:        title
			body:         body
			has_body:     has_body
			content_hash: current_hash
		}
		if allow_heavy_ml && emb_enabled && has_body {
			if has_paged {
				s.flush_sync_batches(mut doc_batch, mut embed_queue, mut &queued_chunks,
					allow_heavy_ml, emb_enabled)!
				s.embed_text(p_str, ml.chunk_paged_text(paged_texts), current_hash)
				s.ml.force_unload_ocr()
				trim_process_heap()
			} else {
				chunks := ml.chunk_plain_text(body)
				if chunks.len > 0 {
					embed_queue << PendingEmbedDoc{
						path:   p_str
						chunks: chunks
						hash:   current_hash
					}
					queued_chunks += chunks.len
				}
			}
		}
		if doc_batch.len >= doc_upsert_batch_size || queued_chunks >= embed_chunk_batch_limit {
			s.flush_sync_batches(mut doc_batch, mut embed_queue, mut &queued_chunks, allow_heavy_ml,
				emb_enabled)!
		}
		updated++
	}

	s.flush_sync_batches(mut doc_batch, mut embed_queue, mut &queued_chunks, allow_heavy_ml,
		emb_enabled)!

	if s.verbose {
		finish_sync_progress()
	}
	mutated := updated > 0 || moved > 0 || removed_paths.len > 0
	if full_sync {
		if mutated || !os.is_file(s.cfg.cache_txt) {
			write_compat_files(s.cfg.cache_txt, s.cfg.rev_file, entries)!
		}
	} else if mutated {
		bump_revision(s.cfg.rev_file)
	}
	if mutated {
		s.ml.force_unload_all()
		trim_process_heap()
	}
	return domain.SyncSummary{
		total:          entries.len
		updated:        updated
		moved:          moved
		removed:        removed_paths.len
		pending_images: pending_images
	}
}
