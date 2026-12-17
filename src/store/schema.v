module store

import db.sqlite

pub const schema_version = 15

pub fn init_schema(mut db sqlite.DB) ! {
	ver := db.q_int('PRAGMA user_version;')!
	if ver == schema_version {
		return
	}
	if ver == 0 {
		db.exec('PRAGMA auto_vacuum = INCREMENTAL;')!
	}
	db.journal_mode(.wal)!

	// Non-destructive v13/v14 -> v15 upgrade: add new columns & files_trigram without dropping index data.
	if ver == 13 || ver == 14 {
		if ver == 13 {
			for alter in [
				'ALTER TABLE files ADD COLUMN pinned INTEGER DEFAULT 0;',
				"ALTER TABLE files ADD COLUMN entry_kind TEXT DEFAULT '';",
				"ALTER TABLE image_cache ADD COLUMN meta_text TEXT DEFAULT '';",
				"ALTER TABLE image_cache ADD COLUMN tags_text TEXT DEFAULT '';",
				"ALTER TABLE image_cache ADD COLUMN caption_text TEXT DEFAULT '';",
				"ALTER TABLE pdf_pages ADD COLUMN page_hash TEXT DEFAULT '';",
			] {
				db.exec(alter) or {}
			}
		}
		db.exec("CREATE VIRTUAL TABLE IF NOT EXISTS files_trigram USING fts5(path UNINDEXED, title, body, tokenize='trigram', detail='none');")!
		db.exec('DELETE FROM files_trigram;') or {}
		db.exec('INSERT INTO files_trigram(path, title, body) SELECT path, title, body FROM files_fts;') or {}
		db.exec('PRAGMA user_version = ${schema_version};')!
		return
	}

	if ver > 0 && ver < 13 {
		for tbl in ['doc_terms', 'term_postings', 'idf_stats', 'worker_metrics', 'inode_map',
			'doc_meta', 'content_hashes', 'files_fts', 'pdf_pages_fts', 'pdf_pages_trigram',
			'pdf_pages', 'files'] {
			db.exec('DROP TABLE IF EXISTS ${tbl};')!
		}
	}

	sql db {
		create table FileRow
		create table ImageCacheRow
		create table PdfPageRow
		create table EmbeddingVectorRow
		create table ModelJobRow
	}!

	stmts := [
		'CREATE INDEX IF NOT EXISTS idx_files_dev_ino ON files(dev, ino);',
		'CREATE INDEX IF NOT EXISTS idx_files_name_lower ON files(name_lower);',
		"CREATE VIRTUAL TABLE IF NOT EXISTS files_fts USING fts5(path UNINDEXED, title, body, tokenize='porter unicode61');",
		"CREATE VIRTUAL TABLE IF NOT EXISTS files_trigram USING fts5(path UNINDEXED, title, body, tokenize='trigram', detail='none');",
		"CREATE VIRTUAL TABLE IF NOT EXISTS pdf_pages_fts USING fts5(path UNINDEXED, page_no UNINDEXED, body, content='pdf_pages', content_rowid='id', tokenize='porter unicode61');",
		"CREATE VIRTUAL TABLE IF NOT EXISTS pdf_pages_trigram USING fts5(body, content='pdf_pages', content_rowid='id', tokenize='trigram', detail='none');",
		'CREATE TRIGGER IF NOT EXISTS pdf_pages_ai AFTER INSERT ON pdf_pages BEGIN
			INSERT INTO pdf_pages_fts(rowid, path, page_no, body) VALUES (new.id, new.path, new.page_no, new.body);
			INSERT INTO pdf_pages_trigram(rowid, body) VALUES (new.id, new.body);
		END;',
		"CREATE TRIGGER IF NOT EXISTS pdf_pages_ad AFTER DELETE ON pdf_pages BEGIN
			INSERT INTO pdf_pages_fts(pdf_pages_fts, rowid, path, page_no, body) VALUES('delete', old.id, old.path, old.page_no, old.body);
			INSERT INTO pdf_pages_trigram(pdf_pages_trigram, rowid, body) VALUES('delete', old.id, old.body);
		END;",
		"CREATE TRIGGER IF NOT EXISTS pdf_pages_au AFTER UPDATE ON pdf_pages BEGIN
			INSERT INTO pdf_pages_fts(pdf_pages_fts, rowid, path, page_no, body) VALUES('delete', old.id, old.path, old.page_no, old.body);
			INSERT INTO pdf_pages_trigram(pdf_pages_trigram, rowid, body) VALUES('delete', old.id, old.body);
			INSERT INTO pdf_pages_fts(rowid, path, page_no, body) VALUES (new.id, new.path, new.page_no, new.body);
			INSERT INTO pdf_pages_trigram(rowid, body) VALUES (new.id, new.body);
		END;",
		'CREATE INDEX IF NOT EXISTS idx_pdf_pages_path ON pdf_pages(path, page_no);',
		'CREATE INDEX IF NOT EXISTS idx_embedding_model_modality ON embedding_vectors(model_id, modality);',
		'CREATE INDEX IF NOT EXISTS idx_embedding_path_model ON embedding_vectors(path, model_id, modality);',
		'CREATE INDEX IF NOT EXISTS idx_model_jobs_status ON model_jobs(status, updated_at);',
	]
	for s in stmts {
		db.exec(s)!
	}
	db.exec('PRAGMA user_version = ${schema_version};')!
}
