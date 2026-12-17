module app

import os
import strings
import time
import domain
import fs
import ml

fn print_sync_progress(done int, total int, updated int, path string, kind string, action string) {
	if total <= 0 {
		return
	}
	pct := if done >= total { 100 } else { (done * 100) / total }
	filled := (pct * 16) / 100
	bar := strings.repeat(`█`, filled) + strings.repeat(`░`, 16 - filled)
	name := domain.take_runes(os.base(path), 36)
	line := '[${bar}] ${done}/${total} (${pct}%) · updated ${updated} · ${action} [${kind}] ${name}'
	if os.is_atty(2) > 0 {
		eprint('\r\x1b[2K${line}')
		flush_stderr()
	} else if done == total || action == 'indexing' {
		eprintln(line)
	}
}

fn finish_sync_progress() {
	if os.is_atty(2) > 0 {
		eprint('\r\x1b[2K')
		flush_stderr()
	}
}

fn is_under_roots(path string, roots []string) bool {
	for r in roots {
		clean := r.trim_right('/')
		if path == clean || path.starts_with('${clean}/') {
			return true
		}
	}
	return false
}

fn entry_kind_from_file_kind(kind fs.FileKind, is_dir bool, has_body bool) string {
	if is_dir {
		return 'dir'
	}
	return match kind {
		.calendar { 'event' }
		.contact { 'contact' }
		.note { 'note' }
		.image { 'image' }
		else { if has_body { 'doc' } else { 'file' } }
	}
}

// Index paged documents: ZIM archives, ICS calendars, VCF contacts, PDFs, and handwritten notes.
fn (mut s SyncService) index_paged_document(p_str string, kind fs.FileKind, hash string, allow_heavy_ml bool, emb_enabled bool) !([]fs.ExtractedPage, bool) {
	if kind == .zim {
		pages := fs.extract_zim_pages(p_str, s.cfg.settings.indexing.documents.zim_max_pages)
		return pages, pages.len > 0
	}
	if kind == .calendar {
		pages := fs.extract_ics_entries(p_str)
		return pages, pages.len > 0
	}
	if kind == .contact {
		pages := fs.extract_vcf_entries(p_str)
		return pages, pages.len > 0
	}

	is_note := kind == .note
	note_bin := s.cfg.settings.indexing.notes.binary
	pages := if is_note {
		fs.extract_note_pages_with_limit(p_str, note_bin, s.cfg.settings.indexing.notes.page_limit,
			s.cfg.settings.indexing.max_text_chars)
	} else {
		fs.extract_pdf_pages_with_limit(p_str, s.cfg.settings.indexing.pdf.page_limit,
			s.cfg.settings.indexing.pdf.max_chars)
	}
	if is_note && domain.file_ext_lower(p_str) == 'svgz' && pages.len == 0 {
		return []fs.ExtractedPage{}, true
	}

	// Per-page OCR cache for handwritten notes: skip re-OCRing pages whose rendered PNG didn't change!
	prev_pages := if is_note {
		s.repo.load_page_ocr_cache(p_str) or { map[int]fs.ExtractedPage{} }
	} else {
		map[int]fs.ExtractedPage{}
	}

	mut indexed := []fs.ExtractedPage{cap: pages.len}
	ocr_enabled := if is_note {
		s.cfg.settings.indexing.notes.ocr_pages
	} else {
		s.cfg.settings.indexing.pdf.ocr_scanned_pages
	}
	mut pdf_img_count := 0
	mut note_clip_count := 0

	for pg in pages {
		if !daemon_is_running() {
			break
		}
		s.maybe_heartbeat()
		mut page_text, mut cached_preview, mut page_hash := pg.body, pg.preview, ''
		needs_ocr := (is_note || page_text.trim_space().runes().len < 30) && ocr_enabled
		mut tmp_ocr, mut ocr_target := '', ''

		if needs_ocr && allow_heavy_ml && !s.heavy_ml_guard().paused {
			if is_note {
				s.temp_ocr_seq++
				if t := fs.render_note_page_for_ocr_temp(p_str, pg.page_no, note_bin, s.temp_ocr_seq) {
					tmp_ocr, ocr_target = t, t
					page_hash = fs.hash_file_blake3(t) or { '' }
					// Reuse cached OCR text if this rendered note page is byte-identical!
					if prev := prev_pages[pg.page_no] {
						if page_hash.len > 0 && prev.page_hash == page_hash && prev.body.len > 0 {
							page_text = prev.body
							os.rm(tmp_ocr) or {}
							tmp_ocr, ocr_target = '', ''
						}
					}
				}
			} else if r := fs.render_pdf_page(p_str, pg.page_no, s.cfg.state_dir) {
				cached_preview, ocr_target = r, r
			}
		}

		if ocr_target.len > 0 {
			if boxes := s.ml.ocr_boxes(ocr_target, is_note) {
				joined := domain.format_markdown(boxes)
				if joined.trim_space().len > 0 {
					page_text = if page_text.trim_space().len == 0 {
						joined
					} else {
						'${page_text}\n${joined}'
					}
				}
			} else {
				eprintln('dsearch: page OCR failed for ${p_str} p.${pg.page_no}: ${err}')
				// Keep previously cached OCR for this page instead of discarding the entire notebook!
				if prev := prev_pages[pg.page_no] {
					if prev.body.len > 0 {
						page_text = prev.body
					}
				}
			}
			// Also compute a CLIP embedding for handwritten note pages so diagrams/sketches are searchable!
			if is_note && emb_enabled && note_clip_count < 24 {
				if cvec := s.ml.embed_image(ocr_target) {
					snip := domain.take_runes(domain.collapse_whitespace(page_text), 220)
					s.repo.upsert_embedding_chunk(p_str, ml.clip_model_id, 'clip', i64(pg.page_no),
						pg.page_no, snip, cvec, hash) or {}
					note_clip_count++
				}
			}
			if tmp_ocr.len > 0 {
				os.rm(tmp_ocr) or {}
			}
			time.sleep(30 * time.millisecond)
		} else if is_note && page_text.trim_space().len == 0 {
			// On battery pause, preserve any previously indexed OCR text for this page.
			if prev := prev_pages[pg.page_no] {
				if prev.body.len > 0 {
					page_text, page_hash = prev.body, prev.page_hash
				}
			}
		}

		// Index embedded images inside PDFs with surrounding page text as context.
		if !is_note && allow_heavy_ml && s.cfg.settings.indexing.images.enabled && pdf_img_count < 12
			&& !s.heavy_ml_guard().paused {
			page_text = s.index_pdf_page_images(p_str, pg.page_no, page_text, hash, emb_enabled,
				mut pdf_img_count)
		}
		indexed << fs.ExtractedPage{
			page_no:   pg.page_no
			body:      page_text
			preview:   cached_preview
			page_hash: page_hash
		}
	}
	return indexed, indexed.len > 0
}
