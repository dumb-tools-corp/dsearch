module store

@[table: 'files']
pub struct FileRow {
pub mut:
	path   string @[primary]
	mtime  i64
	size   i64
	is_dir int @[sql_type: 'INTEGER DEFAULT 0']
}

@[table: 'inode_map']
pub struct InodeMapRow {
pub mut:
	path string @[primary]
	dev  i64
	ino  i64
}

@[table: 'files_fts']
pub struct FileFtsRow {
pub mut:
	path  string
	title string
	body  string
}

@[table: 'doc_terms']
@[unique_key: 'path, term']
pub struct DocTermRow {
pub mut:
	path string
	term string
	tf_w f64
}

@[table: 'term_postings']
@[unique_key: 'term, path']
pub struct TermPostingRow {
pub mut:
	term   string
	path   string
	weight f64
}

@[table: 'idf_stats']
pub struct IdfStatRow {
pub mut:
	term string @[primary]
	idf  f64
}

@[table: 'doc_meta']
pub struct DocMetaRow {
pub mut:
	path     string @[primary]
	has_body int
}

@[table: 'image_cache']
pub struct ImageCacheRow {
pub mut:
	path         string @[primary]
	mtime        i64
	size         i64
	ocr_text     string @[sql_type: "TEXT DEFAULT ''"]
	caption_text string @[sql_type: "TEXT DEFAULT ''"]
}

@[table: 'content_hashes']
pub struct ContentHashRow {
pub mut:
	path         string @[primary]
	content_hash string
	size         i64
	mtime        i64
}

@[table: 'pdf_pages']
@[unique_key: 'path, page_no']
pub struct PdfPageRow {
pub mut:
	path         string
	page_no      int
	content_hash string @[sql_type: "TEXT DEFAULT ''"]
	body         string @[sql_type: "TEXT DEFAULT ''"]
	preview_path string @[sql_type: "TEXT DEFAULT ''"]
}

@[table: 'pdf_pages_fts']
pub struct PdfPageFtsRow {
pub mut:
	path    string
	page_no int
	body    string
}

@[table: 'pdf_pages_trigram']
pub struct PdfPageTrigramRow {
pub mut:
	path    string
	page_no int
	body    string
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

@[table: 'worker_metrics']
pub struct WorkerMetricRow {
pub mut:
	metric_id   int @[primary; serial]
	task        string
	duration_ms i64
	rss_bytes   i64
	items       int
	created_at  i64 @[default: '(unixepoch())']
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
