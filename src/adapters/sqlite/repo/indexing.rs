use super::SqliteIndexRepository;
use crate::domain::document::{CachedImage, EmbeddedChunk, FileEntry, IndexStats};
use crate::domain::search::tfidf::{compute_idf, normalize_doc_weights};
use crate::error::{DsearchError, Result};
use rusqlite::{params, Connection, OptionalExtension};
use std::collections::{HashMap, HashSet};
use std::fs;

const INDEXED_TABLES: &[&str] = &[
    "files",
    "inode_map",
    "files_fts",
    "doc_terms",
    "term_postings",
    "doc_meta",
    "image_cache",
    "content_hashes",
    "pdf_pages",
    "pdf_pages_fts",
    "pdf_pages_trigram",
    "embedding_vectors",
    "model_jobs",
];

impl SqliteIndexRepository {
    fn rebuild_sparse_index(&self, conn: &mut Connection) -> Result<()> {
        let total_docs: usize =
            conn.query_row("SELECT COUNT(*) FROM doc_meta", [], |r| r.get(0))?;
        if total_docs == 0 {
            conn.execute("DELETE FROM idf_stats", [])?;
            conn.execute("DELETE FROM term_postings", [])?;
            return Ok(());
        }

        let mut has_body_map: HashMap<String, bool> = HashMap::with_capacity(total_docs);
        {
            let mut stmt = conn.prepare("SELECT path, has_body FROM doc_meta")?;
            let rows = stmt.query_map([], |r| {
                let p: String = r.get(0)?;
                let hb: i64 = r.get(1)?;
                Ok((p, hb != 0))
            })?;
            for row in rows {
                let (p, hb) = row?;
                has_body_map.insert(p, hb);
            }
        }

        let mut idf_map: HashMap<String, f64> = HashMap::new();
        {
            let mut stmt = conn.prepare("SELECT term, COUNT(*) FROM doc_terms GROUP BY term")?;
            let rows = stmt.query_map([], |r| {
                let t: String = r.get(0)?;
                let df: usize = r.get(1)?;
                Ok((t, df))
            })?;
            for row in rows {
                let (term, df) = row?;
                idf_map.insert(term, compute_idf(total_docs, df));
            }
        }

        let tx = conn.transaction()?;
        tx.execute("DELETE FROM idf_stats", [])?;
        {
            let mut ins = tx.prepare("INSERT INTO idf_stats (term, idf) VALUES (?1, ?2)")?;
            for (term, idf) in &idf_map {
                ins.execute(params![term, idf])?;
            }
        }

        tx.execute("DELETE FROM term_postings", [])?;
        {
            // Stream `doc_terms` via its `(path, term)` primary key instead of
            // materialising every row in memory at once.
            let mut select_terms =
                tx.prepare("SELECT path, term, tf_w FROM doc_terms ORDER BY path")?;
            let mut ins =
                tx.prepare("INSERT INTO term_postings (term, path, weight) VALUES (?1, ?2, ?3)")?;

            let mut cur_path: Option<String> = None;
            let mut cur_items: Vec<(String, f64)> = Vec::new();
            let mut rows = select_terms.query([])?;

            while let Some(row) = rows.next()? {
                let path: String = row.get(0)?;
                let term: String = row.get(1)?;
                let tf_w: f64 = row.get(2)?;

                if cur_path.as_deref() != Some(path.as_str()) {
                    if let Some(ref prev_p) = cur_path {
                        let hb = *has_body_map.get(prev_p).unwrap_or(&false);
                        for (t, norm_w) in normalize_doc_weights(&cur_items, hb) {
                            ins.execute(params![t, prev_p, norm_w])?;
                        }
                        cur_items.clear();
                    }
                    cur_path = Some(path);
                }
                let idf = *idf_map.get(&term).unwrap_or(&1.0);
                cur_items.push((term, tf_w * idf));
            }

            if let Some(ref prev_p) = cur_path {
                let hb = *has_body_map.get(prev_p).unwrap_or(&false);
                for (t, norm_w) in normalize_doc_weights(&cur_items, hb) {
                    ins.execute(params![t, prev_p, norm_w])?;
                }
            }
        }

        tx.commit()?;
        Ok(())
    }

    pub(super) fn replace_pdf_pages_impl(
        &self,
        path: &str,
        pages: &[(i64, String, String)],
        hash: &str,
    ) -> Result<()> {
        let mut conn = self.connect()?;
        let tx = conn.transaction()?;
        tx.execute("DELETE FROM pdf_pages WHERE path=?1", params![path])?;
        tx.execute("DELETE FROM pdf_pages_fts WHERE path=?1", params![path])?;
        tx.execute("DELETE FROM pdf_pages_trigram WHERE path=?1", params![path])?;
        for (page_no, body, preview) in pages {
            tx.execute(
                "INSERT INTO pdf_pages(path,page_no,content_hash,body,preview_path) VALUES(?1,?2,?3,?4,?5)",
                params![path, page_no, hash, body, preview],
            )?;
            tx.execute(
                "INSERT INTO pdf_pages_fts(path,page_no,body) VALUES(?1,?2,?3)",
                params![path, page_no, body],
            )?;
            if !body.trim().is_empty() {
                tx.execute(
                    "INSERT INTO pdf_pages_trigram(path,page_no,body) VALUES(?1,?2,?3)",
                    params![path, page_no, body],
                )?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    pub(super) fn upsert_content_hash_impl(
        &self,
        path: &str,
        hash: &str,
        size: u64,
        mtime: i64,
    ) -> Result<()> {
        let conn = self.connect()?;
        conn.execute(
            "INSERT INTO content_hashes(path,content_hash,size,mtime) VALUES(?1,?2,?3,?4)
             ON CONFLICT(path) DO UPDATE SET content_hash=excluded.content_hash,size=excluded.size,mtime=excluded.mtime",
            params![path, hash, size as i64, mtime],
        )?;
        Ok(())
    }

    pub(super) fn load_content_hashes_impl(&self) -> Result<HashMap<String, String>> {
        let conn = self.connect()?;
        let mut stmt = conn.prepare("SELECT path, content_hash FROM content_hashes")?;
        let rows = stmt.query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?;
        let mut hashes = HashMap::new();
        for row in rows {
            let (path, hash) = row?;
            hashes.insert(path, hash);
        }
        Ok(hashes)
    }

    pub(super) fn upsert_embedding_impl(
        &self,
        path: &str,
        model_id: &str,
        modality: &str,
        vector: &[f32],
        hash: &str,
    ) -> Result<()> {
        if vector.is_empty() || vector.iter().any(|value| !value.is_finite()) {
            return Err(DsearchError::InvalidInput(
                "embedding vector is empty or contains non-finite values".into(),
            ));
        }
        let mut bytes = Vec::with_capacity(vector.len() * 4);
        for value in vector {
            bytes.extend_from_slice(&value.to_le_bytes());
        }
        let conn = self.connect()?;
        conn.execute(
            "INSERT INTO embedding_vectors(path,model_id,modality,chunk_id,page_no,snippet,dimensions,vector,content_hash)
             VALUES(?1,?2,?3,0,NULL,'',?4,?5,?6)
             ON CONFLICT(path,model_id,modality,chunk_id) DO UPDATE SET
                dimensions=excluded.dimensions, vector=excluded.vector,
                content_hash=excluded.content_hash, updated_at=unixepoch()",
            params![path, model_id, modality, vector.len() as i64, bytes, hash],
        )?;
        Ok(())
    }

    pub(super) fn replace_text_embeddings_impl(
        &self,
        path: &str,
        model_id: &str,
        modality: &str,
        chunks: &[EmbeddedChunk],
        hash: &str,
    ) -> Result<()> {
        if chunks.is_empty() {
            return Err(DsearchError::InvalidInput(
                "cannot store zero embedding chunks".into(),
            ));
        }
        let mut conn = self.connect()?;
        let tx = conn.transaction()?;
        tx.execute(
            "DELETE FROM embedding_vectors WHERE path=?1 AND model_id=?2 AND modality=?3",
            params![path, model_id, modality],
        )?;
        {
            let mut ins = tx.prepare(
                "INSERT INTO embedding_vectors
                    (path, model_id, modality, chunk_id, page_no, snippet, dimensions, vector, content_hash)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            )?;
            for chunk in chunks {
                if chunk.vector.is_empty() || chunk.vector.iter().any(|v| !v.is_finite()) {
                    return Err(DsearchError::InvalidInput(
                        "embedding vector is empty or contains non-finite values".into(),
                    ));
                }
                let mut bytes = Vec::with_capacity(chunk.vector.len() * 4);
                for value in &chunk.vector {
                    bytes.extend_from_slice(&value.to_le_bytes());
                }
                ins.execute(params![
                    path,
                    model_id,
                    modality,
                    chunk.chunk_index,
                    chunk.page_no,
                    chunk.snippet,
                    chunk.vector.len() as i64,
                    bytes,
                    hash,
                ])?;
            }
        }
        tx.commit()?;
        Ok(())
    }

    pub(super) fn load_pdf_pages_text_impl(&self, path: &str) -> Result<Vec<(i64, String)>> {
        let conn = self.connect()?;
        let mut stmt = conn.prepare(
            "SELECT page_no, body FROM pdf_pages WHERE path = ?1 ORDER BY page_no",
        )?;
        let rows = stmt.query_map(params![path], |row| Ok((row.get(0)?, row.get(1)?)))?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    pub(super) fn load_embedding_batch_impl(
        &self,
        after_path: &str,
        limit: usize,
    ) -> Result<Vec<(String, String, String)>> {
        let conn = self.connect()?;
        let mut stmt = conn.prepare(
            "SELECT f.path, files_fts.body, COALESCE(content_hashes.content_hash, '')
             FROM files f
             JOIN files_fts ON files_fts.path = f.path
             LEFT JOIN content_hashes ON content_hashes.path = f.path
             WHERE f.is_dir = 0 AND f.path > ?1 AND LENGTH(TRIM(files_fts.body)) > 0
             ORDER BY f.path LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![after_path, limit.max(1) as i64], |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?))
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }

    pub(super) fn has_embedding_impl(
        &self,
        path: &str,
        model_id: &str,
        modality: &str,
    ) -> Result<bool> {
        let conn = self.connect()?;
        let exists: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM embedding_vectors WHERE path=?1 AND model_id=?2 AND modality=?3)",
            params![path, model_id, modality],
            |row| row.get(0),
        )?;
        Ok(exists)
    }

    pub(super) fn load_embedded_paths_impl(
        &self,
        model_id: &str,
        modality: &str,
    ) -> Result<HashSet<String>> {
        let conn = self.connect()?;
        let mut stmt = conn.prepare(
            "SELECT DISTINCT path FROM embedding_vectors WHERE model_id=?1 AND modality=?2",
        )?;
        let rows = stmt.query_map(params![model_id, modality], |row| row.get::<_, String>(0))?;
        let mut out = HashSet::new();
        for row in rows {
            out.insert(row?);
        }
        Ok(out)
    }

    pub(super) fn load_doc_has_body_impl(&self) -> Result<HashMap<String, bool>> {
        let conn = self.connect()?;
        let mut stmt = conn.prepare("SELECT path, has_body FROM doc_meta")?;
        let rows = stmt.query_map([], |row| {
            let p: String = row.get(0)?;
            let hb: i64 = row.get(1)?;
            Ok((p, hb != 0))
        })?;
        let mut out = HashMap::new();
        for row in rows {
            let (p, hb) = row?;
            out.insert(p, hb);
        }
        Ok(out)
    }

    pub(super) fn enqueue_model_job_impl(&self, path: &str, task: &str) -> Result<()> {
        let conn = self.connect()?;
        conn.execute(
            "INSERT INTO model_jobs(path,task,status) VALUES(?1,?2,'queued')
             ON CONFLICT(path,task) DO UPDATE SET
                status=CASE WHEN model_jobs.status IN ('done','failed') THEN 'queued' ELSE model_jobs.status END,
                attempts=CASE WHEN model_jobs.status IN ('done','failed') THEN 0 ELSE model_jobs.attempts END,
                updated_at=unixepoch()",
            params![path, task],
        )?;
        Ok(())
    }

    pub(super) fn claim_model_job_impl(&self, path: &str, task: &str) -> Result<bool> {
        let mut conn = self.connect()?;
        let tx = conn.transaction()?;
        // Recover work left in processing by a crashed process after thirty minutes.
        tx.execute(
            "UPDATE model_jobs SET status='queued', updated_at=unixepoch()
             WHERE status='processing' AND updated_at < unixepoch() - 1800",
            [],
        )?;
        let claimed = tx.execute(
            "UPDATE model_jobs SET status='processing', attempts=attempts+1, updated_at=unixepoch()
             WHERE path=?1 AND task=?2 AND status IN ('queued','failed') AND attempts < 3",
            params![path, task],
        )? > 0;
        tx.commit()?;
        Ok(claimed)
    }

    pub(super) fn complete_model_job_impl(&self, path: &str, task: &str) -> Result<()> {
        let conn = self.connect()?;
        conn.execute(
            "UPDATE model_jobs SET status='done', updated_at=unixepoch()
             WHERE path=?1 AND task=?2",
            params![path, task],
        )?;
        Ok(())
    }

    pub(super) fn fail_model_job_impl(&self, path: &str, task: &str) -> Result<()> {
        let conn = self.connect()?;
        conn.execute(
            "UPDATE model_jobs
             SET status=CASE WHEN attempts >= 3 THEN 'failed' ELSE 'queued' END,
                 updated_at=unixepoch()
             WHERE path=?1 AND task=?2 AND status='processing'",
            params![path, task],
        )?;
        Ok(())
    }

    pub(super) fn model_job_pending_impl(&self, path: &str, task: &str) -> Result<bool> {
        let conn = self.connect()?;
        let pending: bool = conn.query_row(
            "SELECT EXISTS(
                SELECT 1 FROM model_jobs
                WHERE path=?1 AND task=?2 AND status IN ('queued','failed') AND attempts < 3
            )",
            params![path, task],
            |row| row.get(0),
        )?;
        Ok(pending)
    }

    pub(super) fn record_worker_metric_impl(
        &self,
        task: &str,
        duration_ms: u64,
        rss_bytes: u64,
        items: usize,
    ) -> Result<()> {
        let conn = self.connect()?;
        conn.execute(
            "INSERT INTO worker_metrics(task, duration_ms, rss_bytes, items)
             VALUES(?1, ?2, ?3, ?4)",
            params![task, duration_ms as i64, rss_bytes as i64, items as i64],
        )?;
        let last_id = conn.last_insert_rowid();
        if last_id > 1000 && last_id % 100 == 0 {
            let _ = conn.execute(
                "DELETE FROM worker_metrics WHERE metric_id <= ?1",
                params![last_id - 1000],
            );
        }
        Ok(())
    }

    pub(super) fn load_file_records_impl(&self) -> Result<HashMap<String, (i64, u64)>> {
        let conn = self.connect()?;
        let mut stmt = conn.prepare("SELECT path, mtime, size FROM files")?;
        let rows = stmt.query_map([], |r| {
            let p: String = r.get(0)?;
            let mt: i64 = r.get(1)?;
            let sz: i64 = r.get(2)?;
            Ok((p, (mt, sz.max(0) as u64)))
        })?;
        let mut out = HashMap::new();
        for row in rows {
            let (p, meta) = row?;
            out.insert(p, meta);
        }
        Ok(out)
    }

    pub(super) fn load_image_cache_impl(&self) -> Result<HashMap<String, CachedImage>> {
        let conn = self.connect()?;
        let mut stmt =
            conn.prepare("SELECT path, mtime, size, ocr_text, caption_text FROM image_cache")?;
        let rows = stmt.query_map([], |r| {
            let sz: i64 = r.get(2)?;
            Ok(CachedImage {
                path: r.get(0)?,
                mtime: r.get(1)?,
                size: sz.max(0) as u64,
                ocr_text: r.get(3)?,
                caption_text: r.get(4)?,
            })
        })?;
        let mut out = HashMap::new();
        for row in rows {
            let ic = row?;
            out.insert(ic.path.clone(), ic);
        }
        Ok(out)
    }

    pub(super) fn find_by_inode_impl(&self, dev: u64, ino: u64) -> Result<Option<String>> {
        let conn = self.connect()?;
        let res = conn
            .query_row(
                "SELECT path FROM inode_map WHERE dev = ?1 AND ino = ?2 LIMIT 1",
                params![dev as i64, ino as i64],
                |r| r.get::<_, String>(0),
            )
            .optional()?;
        Ok(res)
    }

    pub(super) fn upsert_document_impl(
        &self,
        entry: &FileEntry,
        title: &str,
        body: &str,
        has_body: bool,
        terms: &[(String, f64)],
    ) -> Result<()> {
        let p_str = entry.path.to_string_lossy();
        let mut conn = self.connect()?;
        let tx = conn.transaction()?;

        tx.execute(
            "DELETE FROM files_fts WHERE path = ?1",
            params![p_str.as_ref()],
        )?;
        tx.execute(
            "INSERT INTO files_fts (path, title, body) VALUES (?1, ?2, ?3)",
            params![p_str.as_ref(), title, body],
        )?;

        tx.execute(
            "DELETE FROM doc_terms WHERE path = ?1",
            params![p_str.as_ref()],
        )?;
        {
            let mut ins =
                tx.prepare("INSERT INTO doc_terms (path, term, tf_w) VALUES (?1, ?2, ?3)")?;
            for (t, w) in terms {
                ins.execute(params![p_str.as_ref(), t, w])?;
            }
        }

        tx.execute(
            "INSERT OR REPLACE INTO doc_meta (path, has_body) VALUES (?1, ?2)",
            params![p_str.as_ref(), if has_body { 1 } else { 0 }],
        )?;
        tx.execute(
            "INSERT OR REPLACE INTO files (path, mtime, size, is_dir) VALUES (?1, ?2, ?3, ?4)",
            params![
                p_str.as_ref(),
                entry.mtime,
                entry.size as i64,
                if entry.is_dir { 1 } else { 0 }
            ],
        )?;
        if entry.ino != 0 {
            tx.execute(
                "INSERT OR REPLACE INTO inode_map (path, dev, ino) VALUES (?1, ?2, ?3)",
                params![p_str.as_ref(), entry.dev as i64, entry.ino as i64],
            )?;
        }

        tx.commit()?;
        Ok(())
    }

    pub(super) fn upsert_image_cache_impl(&self, img: &CachedImage) -> Result<()> {
        let conn = self.connect()?;
        conn.execute(
            "INSERT OR REPLACE INTO image_cache (path, mtime, size, ocr_text, caption_text)
             VALUES (?1, ?2, ?3, ?4, ?5)",
            params![
                img.path,
                img.mtime,
                img.size as i64,
                img.ocr_text,
                img.caption_text
            ],
        )?;
        Ok(())
    }

    pub(super) fn rename_path_impl(
        &self,
        old_path: &str,
        new_path: &str,
        is_dir: bool,
    ) -> Result<usize> {
        let mut conn = self.connect()?;
        let tx = conn.transaction()?;

        let mut affected = 0usize;
        if is_dir {
            let prefix_start = (old_path.chars().count() + 1) as i64;
            for tbl in INDEXED_TABLES {
                tx.execute(
                    &format!("DELETE FROM {tbl} WHERE path = ?1 OR path LIKE ?1 || '/%'"),
                    params![new_path],
                )?;
                let n = tx.execute(
                    &format!(
                        "UPDATE {tbl} SET path = ?1 || substr(path, ?2)
                         WHERE path = ?3 OR path LIKE ?3 || '/%'"
                    ),
                    params![new_path, prefix_start, old_path],
                )?;
                if *tbl == "files" {
                    affected += n;
                }
            }
        } else {
            for tbl in INDEXED_TABLES {
                tx.execute(
                    &format!("DELETE FROM {tbl} WHERE path = ?1"),
                    params![new_path],
                )?;
                let n = tx.execute(
                    &format!("UPDATE {tbl} SET path = ?1 WHERE path = ?2"),
                    params![new_path, old_path],
                )?;
                if *tbl == "files" {
                    affected += n;
                }
            }
            // Mark files.mtime = -1 so `sync` refreshes filename tokens while keeping image_cache intact
            tx.execute(
                "UPDATE files SET mtime = -1 WHERE path = ?1",
                params![new_path],
            )?;
        }

        tx.commit()?;
        Ok(affected)
    }

    pub(super) fn delete_path_impl(&self, target: &str, is_dir: bool) -> Result<usize> {
        let mut conn = self.connect()?;
        let tx = conn.transaction()?;

        let mut deleted = 0usize;
        for tbl in INDEXED_TABLES {
            let n = if is_dir {
                tx.execute(
                    &format!("DELETE FROM {tbl} WHERE path = ?1 OR path LIKE ?1 || '/%'"),
                    params![target],
                )?
            } else {
                tx.execute(
                    &format!("DELETE FROM {tbl} WHERE path = ?1"),
                    params![target],
                )?
            };
            if *tbl == "files" {
                deleted += n;
            }
        }
        tx.commit()?;
        if deleted > 0 {
            self.rebuild_sparse_index_if_needed_impl(true)?;
        }
        Ok(deleted)
    }

    pub(super) fn remove_paths_impl(&self, paths: &[String]) -> Result<()> {
        let mut conn = self.connect()?;
        let tx = conn.transaction()?;
        for tbl in INDEXED_TABLES {
            let mut stmt = tx.prepare(&format!("DELETE FROM {tbl} WHERE path = ?1"))?;
            for p in paths {
                stmt.execute(params![p])?;
            }
        }
        tx.commit()?;
        if !paths.is_empty() {
            self.rebuild_sparse_index_if_needed_impl(true)?;
        }
        Ok(())
    }

    pub(super) fn rebuild_sparse_index_if_needed_impl(&self, force: bool) -> Result<()> {
        let mut conn = self.connect()?;
        let postings_count: usize =
            conn.query_row("SELECT COUNT(*) FROM term_postings", [], |r| r.get(0))?;
        let files_count: usize = conn.query_row("SELECT COUNT(*) FROM files", [], |r| r.get(0))?;

        if force || (files_count > 0 && postings_count == 0) {
            self.rebuild_sparse_index(&mut conn)?;
        }
        Ok(())
    }

    pub(super) fn stats_impl(&self, image_sync_running: bool) -> Result<IndexStats> {
        if !self.db_path.exists() {
            return Ok(IndexStats {
                indexed_files: 0,
                indexed_images: 0,
                captioned_images: 0,
                ocr_images: 0,
                image_sync_running,
                posting_rows: 0,
                idf_terms: 0,
                db_bytes: 0,
            });
        }
        let conn = self.connect()?;
        let indexed_files: usize =
            conn.query_row("SELECT COUNT(*) FROM files", [], |r| r.get(0))?;
        let indexed_images: usize =
            conn.query_row("SELECT COUNT(*) FROM image_cache", [], |r| r.get(0))?;
        let captioned_images: usize = conn.query_row(
            "SELECT COUNT(*) FROM image_cache WHERE LENGTH(TRIM(caption_text)) > 0",
            [],
            |r| r.get(0),
        )?;
        let ocr_images: usize = conn.query_row(
            "SELECT COUNT(*) FROM image_cache WHERE LENGTH(TRIM(ocr_text)) > 0",
            [],
            |r| r.get(0),
        )?;
        let posting_rows: usize =
            conn.query_row("SELECT COUNT(*) FROM term_postings", [], |r| r.get(0))?;
        let idf_terms: usize =
            conn.query_row("SELECT COUNT(*) FROM idf_stats", [], |r| r.get(0))?;
        let db_bytes = fs::metadata(&self.db_path).map(|m| m.len()).unwrap_or(0);

        Ok(IndexStats {
            indexed_files,
            indexed_images,
            captioned_images,
            ocr_images,
            image_sync_running,
            posting_rows,
            idf_terms,
            db_bytes,
        })
    }

    pub(super) fn all_indexed_paths_impl(&self) -> Result<Vec<(String, bool)>> {
        let conn = self.connect()?;
        let mut stmt = conn.prepare("SELECT path, is_dir FROM files ORDER BY path")?;
        let rows = stmt.query_map([], |r| {
            let p: String = r.get(0)?;
            let d: i64 = r.get(1)?;
            Ok((p, d != 0))
        })?;
        let mut out = Vec::new();
        for row in rows {
            out.push(row?);
        }
        Ok(out)
    }
}
