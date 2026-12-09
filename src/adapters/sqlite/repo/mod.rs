mod indexing;
mod schema;
mod search;

use crate::domain::document::{CachedImage, EmbeddedChunk, FileEntry, IndexStats, SearchHit};
use crate::error::Result;
use crate::ports::repository::IndexRepository;
use rusqlite::Connection;
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};

pub struct SqliteIndexRepository {
    pub(super) db_path: PathBuf,
}

impl SqliteIndexRepository {
    pub fn open(db_path: &Path) -> Result<Self> {
        if let Some(parent) = db_path.parent() {
            fs::create_dir_all(parent)?;
        }
        let repo = Self {
            db_path: db_path.to_path_buf(),
        };
        let conn = repo.connect()?;
        schema::init_schema(&conn)?;
        Ok(repo)
    }

    pub(super) fn connect(&self) -> Result<Connection> {
        let conn = Connection::open(&self.db_path)?;
        conn.busy_timeout(std::time::Duration::from_secs(15))?;
        conn.execute_batch(
            "PRAGMA synchronous=NORMAL;
             PRAGMA cache_size=-2000;
             PRAGMA temp_store=FILE;",
        )?;
        Ok(conn)
    }
}

impl IndexRepository for SqliteIndexRepository {
    fn replace_pdf_pages(
        &self,
        path: &str,
        pages: &[(i64, String, String)],
        hash: &str,
    ) -> Result<()> {
        self.replace_pdf_pages_impl(path, pages, hash)
    }

    fn upsert_content_hash(&self, path: &str, hash: &str, size: u64, mtime: i64) -> Result<()> {
        self.upsert_content_hash_impl(path, hash, size, mtime)
    }

    fn load_content_hashes(&self) -> Result<HashMap<String, String>> {
        self.load_content_hashes_impl()
    }

    fn upsert_embedding(
        &self,
        path: &str,
        model_id: &str,
        modality: &str,
        vector: &[f32],
        hash: &str,
    ) -> Result<()> {
        self.upsert_embedding_impl(path, model_id, modality, vector, hash)
    }

    fn replace_text_embeddings(
        &self,
        path: &str,
        model_id: &str,
        modality: &str,
        chunks: &[EmbeddedChunk],
        hash: &str,
    ) -> Result<()> {
        self.replace_text_embeddings_impl(path, model_id, modality, chunks, hash)
    }

    fn load_pdf_pages_text(&self, path: &str) -> Result<Vec<(i64, String)>> {
        self.load_pdf_pages_text_impl(path)
    }

    fn load_embedding_batch(
        &self,
        after_path: &str,
        limit: usize,
    ) -> Result<Vec<(String, String, String)>> {
        self.load_embedding_batch_impl(after_path, limit)
    }

    fn has_embedding(&self, path: &str, model_id: &str, modality: &str) -> Result<bool> {
        self.has_embedding_impl(path, model_id, modality)
    }

    fn load_embedded_paths(&self, model_id: &str, modality: &str) -> Result<HashSet<String>> {
        self.load_embedded_paths_impl(model_id, modality)
    }

    fn load_doc_has_body(&self) -> Result<HashMap<String, bool>> {
        self.load_doc_has_body_impl()
    }

    fn semantic_search(
        &self,
        query_vector: &[f32],
        model_id: &str,
        modality: &str,
        limit: usize,
    ) -> Result<Vec<SearchHit>> {
        self.semantic_search_impl(query_vector, model_id, modality, limit)
    }

    fn enqueue_model_job(&self, path: &str, task: &str) -> Result<()> {
        self.enqueue_model_job_impl(path, task)
    }

    fn claim_model_job(&self, path: &str, task: &str) -> Result<bool> {
        self.claim_model_job_impl(path, task)
    }

    fn complete_model_job(&self, path: &str, task: &str) -> Result<()> {
        self.complete_model_job_impl(path, task)
    }

    fn fail_model_job(&self, path: &str, task: &str) -> Result<()> {
        self.fail_model_job_impl(path, task)
    }

    fn model_job_pending(&self, path: &str, task: &str) -> Result<bool> {
        self.model_job_pending_impl(path, task)
    }

    fn record_worker_metric(
        &self,
        task: &str,
        duration_ms: u64,
        rss_bytes: u64,
        items: usize,
    ) -> Result<()> {
        self.record_worker_metric_impl(task, duration_ms, rss_bytes, items)
    }

    fn load_file_records(&self) -> Result<HashMap<String, (i64, u64)>> {
        self.load_file_records_impl()
    }

    fn load_image_cache(&self) -> Result<HashMap<String, CachedImage>> {
        self.load_image_cache_impl()
    }

    fn find_by_inode(&self, dev: u64, ino: u64) -> Result<Option<String>> {
        self.find_by_inode_impl(dev, ino)
    }

    fn upsert_document(
        &self,
        entry: &FileEntry,
        title: &str,
        body: &str,
        has_body: bool,
        terms: &[(String, f64)],
    ) -> Result<()> {
        self.upsert_document_impl(entry, title, body, has_body, terms)
    }

    fn upsert_image_cache(&self, img: &CachedImage) -> Result<()> {
        self.upsert_image_cache_impl(img)
    }

    fn rename_path(&self, old_path: &str, new_path: &str, is_dir: bool) -> Result<usize> {
        self.rename_path_impl(old_path, new_path, is_dir)
    }

    fn delete_path(&self, target: &str, is_dir: bool) -> Result<usize> {
        self.delete_path_impl(target, is_dir)
    }

    fn remove_paths(&self, paths: &[String]) -> Result<()> {
        self.remove_paths_impl(paths)
    }

    fn rebuild_sparse_index_if_needed(&self, force: bool) -> Result<()> {
        self.rebuild_sparse_index_if_needed_impl(force)
    }

    fn search(&self, query: &str, limit: usize, mode: &str) -> Result<Vec<SearchHit>> {
        self.search_impl(query, limit, mode)
    }

    fn list_recent_files(&self, limit: usize) -> Result<Vec<SearchHit>> {
        self.list_recent_files_impl(limit)
    }

    fn stats(&self, image_sync_running: bool) -> Result<IndexStats> {
        self.stats_impl(image_sync_running)
    }

    fn all_indexed_paths(&self) -> Result<Vec<(String, bool)>> {
        self.all_indexed_paths_impl()
    }
}
