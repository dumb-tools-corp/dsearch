module fs

import os
import x.json2
import config
import domain

#flag -I@VMODROOT/cpp
#include "pdf_ffi.h"

fn C.dsearch_pdf_available() int
fn C.dsearch_pdf_extract_all_pages(path &char, max_pages int, out_page_count &int) &char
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
	images    config.ImageIndexingConfig
	notes     config.NotesIndexingConfig
	documents config.DocumentIndexingConfig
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
	return match e.classify(path, size) {
		.pdf {
			mut cnt := 0
			raw := C.dsearch_pdf_extract_all_pages(&char(path.str), 500, &cnt)
			if raw != unsafe { nil } {
				txt := unsafe { cstring_to_vstring(raw) }
				C.dsearch_pdf_free(raw)
				return domain.take_runes(txt.replace('\x0c', '\n\n'), max_text_chars)
			}
			domain.take_runes(run_cmd_stdout('pdftotext', ['-q', '-enc', 'UTF-8', path, '-']) or { '' },
				max_text_chars)
		}
		.note {
			out := run_cmd_stdout(resolve_note_bin(e.notes.binary), ['text', path]) or { '' }
			domain.take_runes(out.replace('\x0c', '\n\n'), max_text_chars)
		}
		.zip_doc {
			extract_archive_document_text(path, domain.file_ext_lower(path))
		}
		.html {
			domain.take_runes(extract_html_text(os.read_bytes(path) or { return '' }), max_text_chars)
		}
		.plain_text {
			domain.take_runes(os.read_file(path) or { '' }, max_text_chars)
		}
		else {
			''
		}
	}
}

fn resolve_note_bin(note_bin_name string) string {
	return config.resolve_executable(note_bin_name) or { note_bin_name }
}

fn split_formfeed_pages(extracted string, count int, trim bool) []ExtractedPage {
	parts := extracted.split('\x0c')
	mut pages := []ExtractedPage{cap: count}
	for page := 1; page <= count; page++ {
		mut raw := if page - 1 < parts.len { parts[page - 1] } else { '' }
		if trim {
			raw = raw.trim_space()
		}
		pages << ExtractedPage{
			page_no: page
			body:    domain.take_runes(raw, 40_000)
		}
	}
	return pages
}

pub fn extract_pdf_pages(path string, max_pages int) []ExtractedPage {
	lim := if max_pages < 1 { 1 } else if max_pages > 5_000 { 5_000 } else { max_pages }
	// Fast path: in-process PDFium (zero subprocesses, works identically on Linux/macOS/Windows!).
	mut pdf_cnt := 0
	raw := C.dsearch_pdf_extract_all_pages(&char(path.str), lim, &pdf_cnt)
	if raw != unsafe { nil } {
		txt := unsafe { cstring_to_vstring(raw) }
		C.dsearch_pdf_free(raw)
		if pdf_cnt > 0 {
			return split_formfeed_pages(txt, pdf_cnt, false)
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
	return split_formfeed_pages(extracted, n, false)
}

pub fn extract_note_pages_with_bin(path string, note_bin_name string, max_pages int) []ExtractedPage {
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
	return split_formfeed_pages(extracted, n, true)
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
