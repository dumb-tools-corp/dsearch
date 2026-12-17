module store

@[table: 'files']
pub struct FileRow {
pub mut:
	path         string @[primary]
	name_lower   string @[sql_type: "TEXT DEFAULT ''"]
	mtime        i64
	size         i64
	is_dir       int    @[sql_type: 'INTEGER DEFAULT 0']
	dev          i64    @[sql_type: 'INTEGER DEFAULT 0']
	ino          i64    @[sql_type: 'INTEGER DEFAULT 0']
	has_body     int    @[sql_type: 'INTEGER DEFAULT 0']
	content_hash string @[sql_type: "TEXT DEFAULT ''"]
	pinned       int    @[sql_type: 'INTEGER DEFAULT 0']
	entry_kind   string @[sql_type: "TEXT DEFAULT ''"]
}

@[table: 'files_fts']
pub struct FileFtsRow {
pub mut:
	path  string
	title string
	body  string
}

@[table: 'files_trigram']
pub struct FileTrigramRow {
pub mut:
	path  string
	title string
	body  string
}

@[table: 'image_cache']
pub struct ImageCacheRow {
pub mut:
	path         string @[primary]
	mtime        i64
	size         i64
	ocr_text     string @[sql_type: "TEXT DEFAULT ''"]
	meta_text    string @[sql_type: "TEXT DEFAULT ''"]
	tags_text    string @[sql_type: "TEXT DEFAULT ''"]
	caption_text string @[sql_type: "TEXT DEFAULT ''"]
}

@[table: 'pdf_pages']
@[unique_key: 'path, page_no']
pub struct PdfPageRow {
pub mut:
	id           int @[primary; serial]
	path         string
	page_no      int
	content_hash string @[sql_type: "TEXT DEFAULT ''"]
	page_hash    string @[sql_type: "TEXT DEFAULT ''"]
	body         string @[sql_type: "TEXT DEFAULT ''"]
	preview_path string @[sql_type: "TEXT DEFAULT ''"]
}

@[table: 'embedding_vectors']
@[unique_key: 'path, model_id, modality, chunk_id']
pub struct EmbeddingVectorRow {
pub mut:
	path         string
	model_id     string
	modality     string
	chunk_id     i64 @[sql_type: 'INTEGER DEFAULT 0']
	page_no      ?int
	snippet      string @[sql_type: "TEXT DEFAULT ''"]
	dimensions   int
	vector       string @[sql_select: 'hex(vector)'; sql_type: 'BLOB']
	content_hash string
	updated_at   i64 @[sql_type: 'INTEGER DEFAULT (unixepoch())']
}

@[table: 'model_jobs']
@[unique_key: 'path, task']
pub struct ModelJobRow {
pub mut:
	job_id     int @[primary; serial]
	path       string
	task       string
	status     string @[sql_type: "TEXT DEFAULT 'queued'"]
	attempts   int    @[sql_type: 'INTEGER DEFAULT 0']
	updated_at i64    @[sql_type: 'INTEGER DEFAULT (unixepoch())']
}
