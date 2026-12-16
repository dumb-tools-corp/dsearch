module domain

import os

pub struct FileEntry {
pub mut:
	path       string
	mtime      i64
	size       u64
	is_dir     bool
	dev        u64
	ino        u64
	pinned     bool
	entry_kind string
}

pub struct CachedImage {
pub mut:
	path         string
	mtime        i64
	size         u64
	ocr_text     string
	meta_text    string
	tags_text    string
	caption_text string
}

pub struct EmbeddedChunk {
pub mut:
	chunk_index i64
	page_no     int
	snippet     string
	vector      []f32
}

pub struct ScoreBreakdown {
pub mut:
	bm25_raw            f64
	bm25_points         f64
	and_bonus           f64
	coverage            f64
	coverage_multiplier f64
	filename_bonus      f64
	phrase_bonus        f64
	dense_vector_sim    f64
	rrf_score           f64
	final_score         f64
	channels            []string
}

pub struct SearchHit {
pub mut:
	path        string
	name        string
	source      string
	score       f64
	vec         f64
	fts         f64
	coverage    f64
	phrase      bool
	snippet     string
	is_dir      bool @[json: 'isDir']
	page        int
	line        int
	preview     string
	mtime       i64
	size        u64
	has_explain bool @[json: '-']
	explain     ScoreBreakdown
}

pub struct IndexStats {
pub mut:
	indexed_files  int
	indexed_images int
	ocr_images     int
	db_bytes       u64
}

pub struct SyncSummary {
pub mut:
	total          int
	updated        int
	moved          int
	removed        int
	pending_images int
}

pub struct OcrBox {
pub mut:
	box_pts [][2]f64
	text    string
	score   f64
}

pub fn file_ext_lower(path string) string {
	ext := os.file_ext(path)
	return if ext.len <= 1 { '' } else { ext[1..].to_lower() }
}

// Fast extension hint for UI/filter classification; real indexing uses magic-byte content sniffing.
pub fn is_image_extension(path string) bool {
	return file_ext_lower(path) in ['png', 'jpg', 'jpeg', 'webp', 'gif', 'bmp']
}

pub fn resolve_entry_kind(path string, is_dir bool, has_body bool, stored_kind string) string {
	if is_dir {
		return 'dir'
	}
	if stored_kind.len > 0 {
		return stored_kind
	}
	ext := file_ext_lower(path)
	if ext in ['ics', 'ical', 'ifb'] {
		return 'event'
	}
	if ext in ['vcf', 'vcard'] {
		return 'contact'
	}
	if ext in ['scrvn', 'xopp', 'rnote', 'svgz', 'excalidraw'] {
		return 'note'
	}
	if is_image_extension(path) {
		return 'image'
	}
	return if has_body { 'doc' } else { 'file' }
}

pub fn format_image_body(ic &CachedImage) string {
	mut parts := []string{}
	if ic.ocr_text.trim_space().len > 0 {
		parts << '[OCR] ${ic.ocr_text.trim_space()}'
	}
	if ic.meta_text.trim_space().len > 0 {
		parts << '[Meta] ${ic.meta_text.trim_space()}'
	}
	if ic.tags_text.trim_space().len > 0 {
		parts << '[Tags] ${ic.tags_text.trim_space()}'
	}
	if ic.caption_text.trim_space().len > 0 {
		parts << '[Caption] ${ic.caption_text.trim_space()}'
	}
	return parts.join('\n')
}

@[inline]
pub fn hex_nibble(c u8) int {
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
