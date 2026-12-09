module store

import db.sqlite

pub const schema_version = 11

pub fn init_schema(mut db sqlite.DB) ! {
	ver := db.q_int('PRAGMA user_version;')!
	if ver == schema_version {
		return
	}
	db.journal_mode(.wal)!

	sql db {
		create table FileRow
		create table InodeMapRow
		create table DocTermRow
		create table TermPostingRow
		create table IdfStatRow
		create table DocMetaRow
		create table ImageCacheRow
		create table ContentHashRow
		create table PdfPageRow
		create table EmbeddingVectorRow
		create table WorkerMetricRow
		create table ModelJobRow
	}!

	exec_statements(&db, [
		'CREATE INDEX IF NOT EXISTS idx_inode_dev_ino ON inode_map(dev, ino);',
		"CREATE VIRTUAL TABLE IF NOT EXISTS files_fts USING fts5(
			path UNINDEXED,
			title,
			body,
			tokenize='porter unicode61'
		);",
		"CREATE VIRTUAL TABLE IF NOT EXISTS pdf_pages_fts USING fts5(
			path UNINDEXED,
			page_no UNINDEXED,
			body,
			tokenize='unicode61'
		);",
		"CREATE VIRTUAL TABLE IF NOT EXISTS pdf_pages_trigram USING fts5(
			path UNINDEXED,
			page_no UNINDEXED,
			body,
			tokenize='trigram'
		);",
		'CREATE INDEX IF NOT EXISTS idx_embedding_model_modality
			ON embedding_vectors(model_id, modality);',
		'CREATE INDEX IF NOT EXISTS idx_embedding_path_model
			ON embedding_vectors(path, model_id, modality);',
		'CREATE INDEX IF NOT EXISTS idx_worker_metrics_created
			ON worker_metrics(created_at DESC);',
		'CREATE INDEX IF NOT EXISTS idx_model_jobs_status ON model_jobs(status, updated_at);',
	])!

	if ver > 0 && ver < 10 {
		db.begin()!
		defer {
			db.rollback() or {}
		}
		exec_statements(&db, [
			"CREATE TABLE embedding_vectors_v10 (
				path TEXT NOT NULL,
				model_id TEXT NOT NULL,
				modality TEXT NOT NULL,
				chunk_id INTEGER NOT NULL DEFAULT 0,
				page_no INTEGER,
				snippet TEXT NOT NULL DEFAULT '',
				dimensions INTEGER NOT NULL,
				vector BLOB NOT NULL,
				content_hash TEXT NOT NULL,
				updated_at INTEGER NOT NULL DEFAULT (unixepoch()),
				PRIMARY KEY(path, model_id, modality, chunk_id)
			);",
			"INSERT INTO embedding_vectors_v10
				(path, model_id, modality, chunk_id, page_no, snippet, dimensions, vector, content_hash, updated_at)
			SELECT path, model_id, modality, 0, NULL, '', dimensions, vector, content_hash, updated_at
			FROM embedding_vectors
			WHERE modality != 'text';",
			'DROP TABLE embedding_vectors;',
			'ALTER TABLE embedding_vectors_v10 RENAME TO embedding_vectors;',
			'CREATE INDEX IF NOT EXISTS idx_embedding_model_modality
				ON embedding_vectors(model_id, modality);',
			'CREATE INDEX IF NOT EXISTS idx_embedding_path_model
				ON embedding_vectors(path, model_id, modality);',
		])!
		db.commit()!
	}

	if ver > 0 && ver < 11 {
		exec_statements(&db, [
			'DROP TABLE IF EXISTS captured_conversations;',
			'DROP TABLE IF EXISTS messages_fts;',
			'DROP TABLE IF EXISTS messages;',
			'DROP TABLE IF EXISTS conversations;',
			'DROP TABLE IF EXISTS web_visits;',
			'DROP TABLE IF EXISTS web_page_versions;',
			'DROP TABLE IF EXISTS web_pages_fts;',
			'DROP TABLE IF EXISTS web_pages;',
			'UPDATE files SET mtime = 0
			WHERE path IN (SELECT path FROM pdf_pages GROUP BY path HAVING COUNT(*) >= 500);',
			'DELETE FROM content_hashes
			WHERE path IN (SELECT path FROM pdf_pages GROUP BY path HAVING COUNT(*) >= 500);',
			'DELETE FROM model_jobs
			WHERE path IN (SELECT path FROM pdf_pages GROUP BY path HAVING COUNT(*) >= 500);',
			"DELETE FROM embedding_vectors
			WHERE modality = 'text' AND (
				path IN (SELECT path FROM pdf_pages GROUP BY path HAVING COUNT(*) >= 500)
				OR path IN (
					SELECT path FROM embedding_vectors
					WHERE modality = 'text'
					GROUP BY path
					HAVING COUNT(*) >= 256
				)
			);",
		])!
	}

	db.exec('PRAGMA user_version = ${schema_version};')!
}
