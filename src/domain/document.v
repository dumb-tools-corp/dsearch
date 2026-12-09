module domain

import os

pub const image_exts = ['png', 'jpg', 'jpeg', 'webp', 'gif', 'bmp']

pub struct FileEntry {
pub mut:
	path   string
	mtime  i64
	size   u64
	is_dir bool
	dev    u64
	ino    u64
}

pub struct CachedImage {
pub mut:
	path         string
	mtime        i64
	size         u64
	ocr_text     string
	caption_text string
}

pub struct EmbeddedChunk {
pub mut:
	chunk_index i64
	page_no     int // 0 means None (1-based page number when > 0)
	snippet     string
	vector      []f32
}

pub struct ScoreBreakdown {
pub mut:
	tfidf_cosine        f64
	tfidf_points        f64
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
	page        int  // 0 = none
	line        int  // 0 = none
	preview     string
	mtime       i64
	size        u64
	has_explain bool @[json: '-']
	explain     ScoreBreakdown
}

pub struct IndexStats {
pub mut:
	indexed_files      int
	indexed_images     int
	captioned_images   int
	ocr_images         int
	image_sync_running bool
	posting_rows       int
	idf_terms          int
	db_bytes           u64
}

pub struct SyncSummary {
pub mut:
	total                int
	updated              int
	moved                int
	removed              int
	pending_images       int
	image_worker_started bool
}

pub struct OcrBox {
pub mut:
	box_pts [][2]f64
	text    string
	score   f64
}

pub fn file_ext_lower(path string) string {
	ext := os.file_ext(path)
	if ext.len <= 1 {
		return ''
	}
	return ext[1..].to_lower()
}

pub fn is_image_extension(path string) bool {
	ext := file_ext_lower(path)
	return ext in image_exts
}

pub fn compose_image_body(caption_text string, ocr_text string) string {
	mut parts := []string{cap: 2}
	cap := caption_text.trim_space()
	ocr := ocr_text.trim_space()
	if cap.len > 0 {
		parts << '[Caption] ${cap}'
	}
	if ocr.len > 0 {
		parts << '[OCR] ${ocr}'
	}
	return parts.join('\n')
}
