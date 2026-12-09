module store

pub const schema_version = 11

pub fn init_schema(conn &RawConn) ! {
	ver := int(conn.query_i64('PRAGMA user_version;')!)
	if ver == schema_version {
		return
	}
	conn.exec_batch('PRAGMA journal_mode=WAL;')!

	conn.exec_batch('
		CREATE TABLE IF NOT EXISTS files (
			path TEXT PRIMARY KEY,
			mtime INTEGER NOT NULL,
			size INTEGER NOT NULL,
			is_dir INTEGER NOT NULL DEFAULT 0
		);
		CREATE TABLE IF NOT EXISTS inode_map (
			path TEXT PRIMARY KEY,
			dev INTEGER NOT NULL,
			ino INTEGER NOT NULL
		);
		CREATE INDEX IF NOT EXISTS idx_inode_dev_ino ON inode_map(dev, ino);
		CREATE VIRTUAL TABLE IF NOT EXISTS files_fts USING fts5(
			path UNINDEXED,
			title,
			body,
			tokenize=\'porter unicode61\'
		);
		CREATE TABLE IF NOT EXISTS doc_terms (
			path TEXT NOT NULL,
			term TEXT NOT NULL,
			tf_w REAL NOT NULL,
			PRIMARY KEY (path, term)
		);
		CREATE TABLE IF NOT EXISTS term_postings (
			term TEXT NOT NULL,
			path TEXT NOT NULL,
			weight REAL NOT NULL,
			PRIMARY KEY (term, path)
		);
		CREATE TABLE IF NOT EXISTS idf_stats (
			term TEXT PRIMARY KEY,
			idf REAL NOT NULL
		);
		CREATE TABLE IF NOT EXISTS doc_meta (
			path TEXT PRIMARY KEY,
			has_body INTEGER NOT NULL
		);
		CREATE TABLE IF NOT EXISTS image_cache (
			path TEXT PRIMARY KEY,
			mtime INTEGER NOT NULL,
			size INTEGER NOT NULL,
			ocr_text TEXT NOT NULL DEFAULT \'\',
			caption_text TEXT NOT NULL DEFAULT \'\'
		);
		CREATE TABLE IF NOT EXISTS content_hashes (
			path TEXT PRIMARY KEY,
			content_hash TEXT NOT NULL,
			size INTEGER NOT NULL,
			mtime INTEGER NOT NULL
		);
		CREATE TABLE IF NOT EXISTS pdf_pages (
			path TEXT NOT NULL,
			page_no INTEGER NOT NULL,
			content_hash TEXT NOT NULL DEFAULT \'\',
			body TEXT NOT NULL DEFAULT \'\',
			preview_path TEXT NOT NULL DEFAULT \'\',
			PRIMARY KEY(path, page_no)
		);
		CREATE VIRTUAL TABLE IF NOT EXISTS pdf_pages_fts USING fts5(
			path UNINDEXED,
			page_no UNINDEXED,
			body,
			tokenize=\'unicode61\'
		);
		CREATE VIRTUAL TABLE IF NOT EXISTS pdf_pages_trigram USING fts5(
			path UNINDEXED,
			page_no UNINDEXED,
			body,
			tokenize=\'trigram\'
		);
		CREATE TABLE IF NOT EXISTS embedding_vectors (
			path TEXT NOT NULL,
			model_id TEXT NOT NULL,
			modality TEXT NOT NULL,
			chunk_id INTEGER NOT NULL DEFAULT 0,
			page_no INTEGER,
			snippet TEXT NOT NULL DEFAULT \'\',
			dimensions INTEGER NOT NULL,
			vector BLOB NOT NULL,
			content_hash TEXT NOT NULL,
			updated_at INTEGER NOT NULL DEFAULT (unixepoch()),
			PRIMARY KEY(path, model_id, modality, chunk_id)
		);
		CREATE INDEX IF NOT EXISTS idx_embedding_model_modality
			ON embedding_vectors(model_id, modality);
		CREATE INDEX IF NOT EXISTS idx_embedding_path_model
			ON embedding_vectors(path, model_id, modality);
		CREATE TABLE IF NOT EXISTS worker_metrics (
			metric_id INTEGER PRIMARY KEY,
			task TEXT NOT NULL,
			duration_ms INTEGER NOT NULL,
			rss_bytes INTEGER NOT NULL,
			items INTEGER NOT NULL,
			created_at INTEGER NOT NULL DEFAULT (unixepoch())
		);
		CREATE INDEX IF NOT EXISTS idx_worker_metrics_created
			ON worker_metrics(created_at DESC);
		CREATE TABLE IF NOT EXISTS model_jobs (
			job_id INTEGER PRIMARY KEY,
			path TEXT NOT NULL,
			task TEXT NOT NULL,
			status TEXT NOT NULL DEFAULT \'queued\',
			attempts INTEGER NOT NULL DEFAULT 0,
			updated_at INTEGER NOT NULL DEFAULT (unixepoch()),
			UNIQUE(path, task)
		);
		CREATE INDEX IF NOT EXISTS idx_model_jobs_status ON model_jobs(status, updated_at);
	')!

	if ver > 0 && ver < 10 {
		conn.exec_batch('
			BEGIN;
			CREATE TABLE embedding_vectors_v10 (
				path TEXT NOT NULL,
				model_id TEXT NOT NULL,
				modality TEXT NOT NULL,
				chunk_id INTEGER NOT NULL DEFAULT 0,
				page_no INTEGER,
				snippet TEXT NOT NULL DEFAULT \'\',
				dimensions INTEGER NOT NULL,
				vector BLOB NOT NULL,
				content_hash TEXT NOT NULL,
				updated_at INTEGER NOT NULL DEFAULT (unixepoch()),
				PRIMARY KEY(path, model_id, modality, chunk_id)
			);
			INSERT INTO embedding_vectors_v10
				(path, model_id, modality, chunk_id, page_no, snippet, dimensions, vector, content_hash, updated_at)
			SELECT path, model_id, modality, 0, NULL, \'\', dimensions, vector, content_hash, updated_at
			FROM embedding_vectors
			WHERE modality != \'text\';
			DROP TABLE embedding_vectors;
			ALTER TABLE embedding_vectors_v10 RENAME TO embedding_vectors;
			CREATE INDEX IF NOT EXISTS idx_embedding_model_modality
				ON embedding_vectors(model_id, modality);
			CREATE INDEX IF NOT EXISTS idx_embedding_path_model
				ON embedding_vectors(path, model_id, modality);
			COMMIT;
		')!
	}

	if ver > 0 && ver < 11 {
		conn.exec_batch('
			DROP TABLE IF EXISTS captured_conversations;
			DROP TABLE IF EXISTS messages_fts;
			DROP TABLE IF EXISTS messages;
			DROP TABLE IF EXISTS conversations;
			DROP TABLE IF EXISTS web_visits;
			DROP TABLE IF EXISTS web_page_versions;
			DROP TABLE IF EXISTS web_pages_fts;
			DROP TABLE IF EXISTS web_pages;

			UPDATE files SET mtime = 0
			WHERE path IN (SELECT path FROM pdf_pages GROUP BY path HAVING COUNT(*) >= 500);
			DELETE FROM content_hashes
			WHERE path IN (SELECT path FROM pdf_pages GROUP BY path HAVING COUNT(*) >= 500);
			DELETE FROM model_jobs
			WHERE path IN (SELECT path FROM pdf_pages GROUP BY path HAVING COUNT(*) >= 500);
			DELETE FROM embedding_vectors
			WHERE modality = \'text\' AND (
				path IN (SELECT path FROM pdf_pages GROUP BY path HAVING COUNT(*) >= 500)
				OR path IN (
					SELECT path FROM embedding_vectors
					WHERE modality = \'text\'
					GROUP BY path
					HAVING COUNT(*) >= 256
				)
			);
		')!
	}

	conn.exec_batch('PRAGMA user_version = ${schema_version};')!
}
