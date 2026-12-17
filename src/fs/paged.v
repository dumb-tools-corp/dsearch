module fs

import os
import x.json2
import config
import domain

#flag -I@VMODROOT/cpp
#include "pdf_ffi.h"

fn C.dsearch_pdf_available() int
fn C.dsearch_pdf_extract_all_pages(path &char, max_pages int, max_chars int, out_page_count &int) &char
fn C.dsearch_pdf_render_page_png(path &char, page_no int, max_dim int, out_png &char) int
fn C.dsearch_pdf_extract_page_images(path &char, page_no int, out_dir &char, min_dim int, max_images int) int
fn C.dsearch_pdf_free(p voidptr)

pub fn pdfium_available() bool {
	return C.dsearch_pdf_available() != 0
}

pub struct ExtractedPage {
pub mut:
	page_no   int
	body      string
	preview   string
	page_hash string
}

@[heap]
pub struct CompositeTextExtractor {
pub:
	pdf            config.PdfIndexingConfig
	images         config.ImageIndexingConfig
	notes          config.NotesIndexingConfig
	documents      config.DocumentIndexingConfig
	max_text_chars int = max_text_chars
}

pub fn (e &CompositeTextExtractor) classify(path string, size u64) FileKind {
	return sniff_file_kind(path, size, &e.notes, &e.documents)
}

pub fn (e &CompositeTextExtractor) is_extractable_text(path string, size u64) bool {
	if size == 0 || size > max_extract_bytes {
		return false
	}
	k := e.classify(path, size)
	return k in [.plain_text, .html, .pdf, .note, .zip_doc, .zim, .calendar, .contact]
}

pub fn (e &CompositeTextExtractor) is_indexable_image(path string, size u64) bool {
	if !e.images.enabled || size < e.images.min_file_bytes || size > e.images.max_file_bytes {
		return false
	}
	if !domain.is_image_extension(path) && e.classify(path, size) != .image {
		return false
	}
	for comp in os.dir(path).split(os.path_separator) {
		low := comp.to_lower()
		if e.images.excluded_directories.any(it.to_lower() == low) {
			return false
		}
	}
	if dims := get_image_dimensions(path) {
		if dims.width < e.images.min_dimension || dims.height < e.images.min_dimension {
			return false
		}
	}
	return true
}

pub fn (e &CompositeTextExtractor) extract_text(path string, size u64) string {
	if size == 0 || size > max_extract_bytes {
		return ''
	}
	text_lim := if e.max_text_chars > 0 { e.max_text_chars } else { max_text_chars }
	pdf_lim := if e.pdf.max_chars > 0 { e.pdf.max_chars } else { text_lim }
	pdf_pages := if e.pdf.page_limit > 0 { e.pdf.page_limit } else { 2000 }
	return match e.classify(path, size) {
		.pdf {
			mut cnt := 0
			raw := C.dsearch_pdf_extract_all_pages(&char(path.str), pdf_pages, pdf_lim, &cnt)
			if raw != unsafe { nil } {
				txt := unsafe { cstring_to_vstring(raw) }
				C.dsearch_pdf_free(raw)
				return domain.take_runes(txt.replace('\x0c', '\n\n'), pdf_lim)
			}
			domain.take_runes(run_cmd_stdout('pdftotext', ['-q', '-enc', 'UTF-8', path, '-']) or { '' },
				pdf_lim)
		}
		.note {
			out := run_cmd_stdout(resolve_note_bin(e.notes.binary), ['text', path]) or { '' }
			domain.take_runes(out.replace('\x0c', '\n\n'), text_lim)
		}
		.zip_doc {
			extract_archive_document_text_with_limit(path, domain.file_ext_lower(path), text_lim)
		}
		.html {
			domain.take_runes(extract_html_text_with_limit(os.read_bytes(path) or { return '' }, text_lim),
				text_lim)
		}
		.plain_text {
			domain.take_runes(os.read_file(path) or { '' }, text_lim)
		}
		else {
			''
		}
	}
}

fn resolve_note_bin(note_bin_name string) string {
	return config.resolve_executable(note_bin_name) or { note_bin_name }
}

fn split_formfeed_pages(extracted string, count int, trim bool, max_chars int) []ExtractedPage {
	parts := extracted.split('\x0c')
	mut pages := []ExtractedPage{cap: count}
	mut remaining := if max_chars > 0 { max_chars } else { max_text_chars }
	for page := 1; page <= count; page++ {
		mut raw := if page - 1 < parts.len { parts[page - 1] } else { '' }
		if trim {
			raw = raw.trim_space()
		}
		body := if remaining > 0 && raw.len > 0 {
			taken := domain.take_runes(raw, remaining)
			remaining -= taken.runes().len
			taken
		} else {
			''
		}
		pages << ExtractedPage{
			page_no: page
			body:    body
		}
	}
	return pages
}

pub fn extract_pdf_pages(path string, max_pages int) []ExtractedPage {
	return extract_pdf_pages_with_limit(path, max_pages, max_text_chars)
}

pub fn extract_pdf_pages_with_limit(path string, max_pages int, max_chars int) []ExtractedPage {
	lim := if max_pages < 1 { 1 } else if max_pages > 5_000 { 5_000 } else { max_pages }
	char_lim := if max_chars > 0 { max_chars } else { max_text_chars }
	// Fast path: in-process PDFium (zero subprocesses, works identically on Linux/macOS/Windows!).
	mut pdf_cnt := 0
	raw := C.dsearch_pdf_extract_all_pages(&char(path.str), lim, char_lim, &pdf_cnt)
	if raw != unsafe { nil } {
		txt := unsafe { cstring_to_vstring(raw) }
		C.dsearch_pdf_free(raw)
		if pdf_cnt > 0 {
			return split_formfeed_pages(txt, pdf_cnt, false, char_lim)
		}
	}
	info_text := run_cmd_stdout('pdfinfo', [path]) or { return [] }
	mut page_count := 0
	for line in info_text.split_into_lines() {
		if line.starts_with('Pages:') {
			page_count = line.all_after('Pages:').trim_space().int()
			break
		}
	}
	if page_count <= 0 {
		return []
	}
	n := if page_count < lim { page_count } else { lim }
	extracted := run_cmd_stdout('pdftotext', ['-q', '-enc', 'UTF-8', '-layout', '-f', '1', '-l',
		'${n}', path, '-']) or { return [] }
	return split_formfeed_pages(extracted, n, false, char_lim)
}

pub fn extract_note_pages_with_bin(path string, note_bin_name string, max_pages int) []ExtractedPage {
	return extract_note_pages_with_limit(path, note_bin_name, max_pages, max_text_chars)
}

pub fn extract_note_pages_with_limit(path string, note_bin_name string, max_pages int, max_chars int) []ExtractedPage {
	note_bin := resolve_note_bin(note_bin_name)
	info_raw := run_cmd_stdout(note_bin, ['info', path]) or { return [] }
	meta := json2.decode[json2.Any](info_raw) or { return [] }
	page_count := (meta.as_map()['pages'] or { json2.Any(0) }).int()
	if page_count <= 0 {
		return []
	}
	lim := if max_pages < 1 { 1 } else if max_pages > 2_000 { 2_000 } else { max_pages }
	n := if page_count < lim { page_count } else { lim }
	extracted := run_cmd_stdout(note_bin, ['text', path]) or { '' }
	return split_formfeed_pages(extracted, n, true, max_chars)
}

// Extract embedded images from a specific PDF page (PDFium in-process first, Poppler `pdfimages` fallback).
pub fn extract_pdf_page_images(path string, page_no int, state_dir string) []string {
	if page_no < 1 {
		return []
	}
	key := preview_cache_key(path) or { return [] }
	dir := os.join_path(state_dir, 'pdf-images', '${key}-p${page_no}')
	os.mkdir_all(dir) or { return [] }
	pdfium_n := C.dsearch_pdf_extract_page_images(&char(path.str), page_no, &char(dir.str), 128, 4)
	if pdfium_n < 0 {
		if config.resolve_executable('pdfimages') == none {
			return []
		}
		prefix := os.join_path(dir, 'img')
		if !run_cmd_status('pdfimages', ['-png', '-f', '${page_no}', '-l', '${page_no}', path, prefix]) {
			return []
		}
	}
	mut imgs := []string{}
	for name in os.ls(dir) or { return [] } {
		full := os.join_path(dir, name)
		if dims := get_image_dimensions(full) {
			if dims.width >= 128 && dims.height >= 128 {
				imgs << full
				continue
			}
		}
		os.rm(full) or {}
	}
	return imgs
}

pub fn render_pdf_page(path string, page_no int, preview_root string) ?string {
	if page_no < 1 {
		return none
	}
	key := preview_cache_key(path)?
	dir := os.join_path(preview_root, 'pdf-pages', key)
	os.mkdir_all(dir) or { return none }
	output := os.join_path(dir, 'page-${page_no}.png')
	if os.is_file(output) {
		return output
	}
	if C.dsearch_pdf_render_page_png(&char(path.str), page_no, 900, &char(output.str)) != 0
		&& os.is_file(output) {
		return output
	}
	ok := run_cmd_status('pdftoppm', ['-f', '${page_no}', '-l', '${page_no}', '-singlefile',
		'-scale-to', '900', '-png', path, os.join_path(dir, 'page-${page_no}')])
	return if ok && os.is_file(output) { output } else { none }
}

pub fn render_note_page_for_ocr_temp(path string, page_no int, note_bin_name string, seq u64) ?string {
	if page_no < 1 || !os.is_file(path) {
		return none
	}
	tmp := os.join_path(os.temp_dir(), 'dsearch-note-ocr-${os.getpid()}-${seq}-p${page_no}.png')
	if run_cmd_status(resolve_note_bin(note_bin_name), ['render', path, '-p', '${page_no}', '-o',
		tmp, '--scale-to', '1600', '--ocr']) && os.is_file(tmp) {
		return tmp
	}
	os.rm(tmp) or {}
	return none
}

pub fn render_note_page_with_bin(path string, page_no int, preview_root string, note_bin_name string) ?string {
	if page_no < 1 {
		return none
	}
	key := preview_cache_key(path)?
	dir := os.join_path(preview_root, 'note-pages', key)
	os.mkdir_all(dir) or { return none }
	output := os.join_path(dir, 'page-${page_no}.png')
	if os.is_file(output) {
		return output
	}
	ok := run_cmd_status(resolve_note_bin(note_bin_name), ['render', path, '-p', '${page_no}', '-o',
		output, '--scale-to', '900'])
	return if ok && os.is_file(output) { output } else { none }
}

pub fn render_document_preview(path string, page_no int, preview_root string, note_binary string) ?string {
	p := if page_no > 0 { page_no } else { 1 }
	return match domain.file_ext_lower(path) {
		'pdf' { render_pdf_page(path, p, preview_root) }
		'scrvn', 'xopp', 'rnote', 'svgz', 'excalidraw' { render_note_page_with_bin(path, p, preview_root, note_binary) }
		'epub' { render_zip_preview(path, preview_root, true) }
		'docx', 'pptx', 'xlsx', 'odt', 'ods', 'odp', 'odg', 'odf' { render_zip_preview(path, preview_root, false) }
		else { none }
	}
}

// Prune orphaned preview cache directories/files whose source document was deleted or modified.
pub fn prune_preview_cache(state_dir string, valid_keys map[string]bool) int {
	mut pruned := 0
	for sub in ['pdf-pages', 'note-pages'] {
		dir := os.join_path(state_dir, sub)
		if !os.is_dir(dir) {
			continue
		}
		for name in os.ls(dir) or { []string{} } {
			if valid_keys[name] {
				continue
			}
			full := os.join_path(dir, name)
			if os.is_dir(full) {
				os.rmdir_all(full) or { continue }
			} else {
				os.rm(full) or { continue }
			}
			pruned++
		}
	}
	doc_dir := os.join_path(state_dir, 'doc-previews')
	if os.is_dir(doc_dir) {
		for name in os.ls(doc_dir) or { []string{} } {
			stem := name.all_before_last('.')
			if valid_keys[stem] || valid_keys[name] {
				continue
			}
			full := os.join_path(doc_dir, name)
			os.rm(full) or { continue }
			pruned++
		}
	}
	pdf_img_dir := os.join_path(state_dir, 'pdf-images')
	if os.is_dir(pdf_img_dir) {
		for name in os.ls(pdf_img_dir) or { []string{} } {
			full := os.join_path(pdf_img_dir, name)
			if os.is_dir(full) {
				os.rmdir_all(full) or { continue }
			} else {
				os.rm(full) or { continue }
			}
			pruned++
		}
	}
	return pruned
}
