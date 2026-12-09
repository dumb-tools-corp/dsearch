use crate::error::Result;
use rusqlite::Connection;

pub(super) const SCHEMA_VERSION: i32 = 11;

pub(super) fn init_schema(conn: &Connection) -> Result<()> {
    let ver: i32 = conn.query_row("PRAGMA user_version;", [], |r| r.get(0))?;
    if ver == SCHEMA_VERSION {
        return Ok(());
    }
    conn.execute_batch("PRAGMA journal_mode=WAL;")?;

    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS files (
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
            tokenize='porter unicode61'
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
            ocr_text TEXT NOT NULL DEFAULT '',
            caption_text TEXT NOT NULL DEFAULT ''
        );
        CREATE TABLE IF NOT EXISTS content_hashes (
            path TEXT PRIMARY KEY, content_hash TEXT NOT NULL,
            size INTEGER NOT NULL, mtime INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS pdf_pages (
            path TEXT NOT NULL, page_no INTEGER NOT NULL,
            content_hash TEXT NOT NULL DEFAULT '', body TEXT NOT NULL DEFAULT '',
            preview_path TEXT NOT NULL DEFAULT '', PRIMARY KEY(path, page_no)
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS pdf_pages_fts USING fts5(
            path UNINDEXED, page_no UNINDEXED, body, tokenize='unicode61'
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS pdf_pages_trigram USING fts5(
            path UNINDEXED, page_no UNINDEXED, body, tokenize='trigram'
        );
        CREATE TABLE IF NOT EXISTS embedding_vectors (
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
            job_id INTEGER PRIMARY KEY, path TEXT NOT NULL, task TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'queued', attempts INTEGER NOT NULL DEFAULT 0,
            updated_at INTEGER NOT NULL DEFAULT (unixepoch()), UNIQUE(path, task)
        );
        CREATE INDEX IF NOT EXISTS idx_model_jobs_status ON model_jobs(status, updated_at);",
    )?;
    // One-time v7 -> v8 upgrade: invalidate cached empty entries for newly supported
    // document & handwritten-note formats so the next sync extracts, OCRs, and embeds them.
    if ver > 0 && ver < 8 {
        let exts = [
            "%.epub", "%.docx", "%.pptx", "%.xlsx", "%.odt", "%.ods", "%.odp", "%.odg", "%.odf",
            "%.scrvn", "%.xopp", "%.rnote", "%.svgz",
        ];
        for pat in exts {
            let _ = conn.execute(
                "UPDATE files SET mtime = 0 WHERE lower(path) LIKE ?1",
                [pat],
            );
            let _ = conn.execute(
                "DELETE FROM content_hashes WHERE lower(path) LIKE ?1",
                [pat],
            );
            let _ = conn.execute(
                "DELETE FROM model_jobs WHERE lower(path) LIKE ?1",
                [pat],
            );
        }
    }
    // One-time v8 -> v9 upgrade: backfill the trigram index for typo-tolerant
    // page search and invalidate handwritten note entries so they re-OCR with
    // the clean `--ocr` render pipeline and dedicated handwriting recognizer.
    if ver > 0 && ver < 9 {
        let _ = conn.execute_batch(
            "DELETE FROM pdf_pages_trigram;
             INSERT INTO pdf_pages_trigram(path, page_no, body)
             SELECT path, page_no, body FROM pdf_pages WHERE LENGTH(TRIM(body)) > 0;",
        );
        for pat in ["%.scrvn", "%.xopp", "%.rnote", "%.svgz"] {
            let _ = conn.execute(
                "UPDATE files SET mtime = 0 WHERE lower(path) LIKE ?1",
                [pat],
            );
            let _ = conn.execute(
                "DELETE FROM content_hashes WHERE lower(path) LIKE ?1",
                [pat],
            );
            let _ = conn.execute(
                "DELETE FROM model_jobs WHERE lower(path) LIKE ?1",
                [pat],
            );
        }
    }
    // One-time v9 -> v10 upgrade: migrate embedding_vectors to multi-chunk primary key.
    // Preserves existing CLIP image vectors; drops old single-vector text rows so sync/embed
    // backfills per-chunk/per-page vectors.
    if ver > 0 && ver < 10 {
        conn.execute_batch(
            "BEGIN;
             CREATE TABLE embedding_vectors_v10 (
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
             );
             INSERT INTO embedding_vectors_v10
                 (path, model_id, modality, chunk_id, page_no, snippet, dimensions, vector, content_hash, updated_at)
             SELECT path, model_id, modality, 0, NULL, '', dimensions, vector, content_hash, updated_at
             FROM embedding_vectors
             WHERE modality != 'text';
             DROP TABLE embedding_vectors;
             ALTER TABLE embedding_vectors_v10 RENAME TO embedding_vectors;
             CREATE INDEX IF NOT EXISTS idx_embedding_model_modality
                 ON embedding_vectors(model_id, modality);
             CREATE INDEX IF NOT EXISTS idx_embedding_path_model
                 ON embedding_vectors(path, model_id, modality);
             COMMIT;",
        )?;
    }
    // One-time v10 -> v11 upgrade: drop unused AI conversation / web capture tables,
    // and invalidate PDFs that were truncated at the old 500-page cap or 256-chunk cap
    // so the next sync extracts all pages and embeds every chunk.
    if ver > 0 && ver < 11 {
        conn.execute_batch(
            "DROP TABLE IF EXISTS captured_conversations;
             DROP TABLE IF EXISTS messages_fts;
             DROP TABLE IF EXISTS messages;
             DROP TABLE IF EXISTS conversations;
             DROP TABLE IF EXISTS web_visits;
             DROP TABLE IF EXISTS web_page_versions;
             DROP TABLE IF EXISTS web_pages_fts;
             DROP TABLE IF EXISTS web_pages;

             UPDATE files SET mtime = 0
             WHERE path IN (
                 SELECT path FROM pdf_pages GROUP BY path HAVING COUNT(*) >= 500
             );
             DELETE FROM content_hashes
             WHERE path IN (
                 SELECT path FROM pdf_pages GROUP BY path HAVING COUNT(*) >= 500
             );
             DELETE FROM model_jobs
             WHERE path IN (
                 SELECT path FROM pdf_pages GROUP BY path HAVING COUNT(*) >= 500
             );
             DELETE FROM embedding_vectors
             WHERE modality = 'text' AND (
                 path IN (SELECT path FROM pdf_pages GROUP BY path HAVING COUNT(*) >= 500)
                 OR path IN (
                     SELECT path FROM embedding_vectors
                     WHERE modality = 'text'
                     GROUP BY path
                     HAVING COUNT(*) >= 256
                 )
             );",
        )?;
    }
    conn.execute_batch(&format!("PRAGMA user_version = {SCHEMA_VERSION};"))?;
    Ok(())
}
