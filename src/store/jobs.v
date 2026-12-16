module store

import orm
import os
import time
import domain
import fs

pub fn (r &SqliteIndexRepository) has_embedding(path string, model_id string, modality string) !bool {
	db := r.db
	return (sql db {
		select count from EmbeddingVectorRow where path == path && model_id == model_id && modality == modality
	}!) > 0
}

pub fn (r &SqliteIndexRepository) has_any_embeddings(model_id string, modality string) bool {
	rows := r.db.exec_param_many('SELECT 1 FROM embedding_vectors WHERE model_id = ?1 AND modality = ?2 LIMIT 1',
		[model_id, modality]) or { return false }
	return rows.len > 0
}

@[manualfree]
pub fn (r &SqliteIndexRepository) load_embedded_paths(model_id string, modality string) !map[string]bool {
	raw_db := C.dsearch_sql_raw_db(r.vec_conn)
	if raw_db != unsafe { nil } {
		st := C.dsearch_sql_prepare(raw_db, c'SELECT DISTINCT path FROM embedding_vectors WHERE model_id = ?1 AND modality = ?2')
		if st != unsafe { nil } {
			defer {
				C.dsearch_sql_finalize(st)
			}
			C.dsearch_sql_bind_text(st, 1, &char(model_id.str), model_id.len)
			C.dsearch_sql_bind_text(st, 2, &char(modality.str), modality.len)
			mut out := map[string]bool{}
			for C.dsearch_sql_step_row(st) != 0 {
				p := sql_col_str(st, 0)
				if p.len > 0 {
					out[p] = true
				}
			}
			return out
		}
	}
	rows := r.db.exec_param_many('SELECT DISTINCT path FROM embedding_vectors WHERE model_id = ?1 AND modality = ?2',
		[model_id, modality])!
	mut out := map[string]bool{}
	for row in rows {
		if row.vals.len > 0 {
			out[row.vals[0]] = true
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) load_embedding_batch(after_path string, limit int) ![]EmbedBatchItem {
	lim := if limit > 0 { limit } else { 1 }
	rows := r.db.exec_param_many("SELECT f.path, COALESCE(files_fts.body, ''), f.content_hash
		FROM files f
		LEFT JOIN files_fts ON files_fts.path = f.path
		WHERE f.is_dir = 0 AND f.has_body = 1 AND f.path > ?1
		ORDER BY f.path LIMIT CAST(?2 AS INTEGER)",
		[after_path, lim.str()])!
	return rows.map(EmbedBatchItem{
		path: it.vals[0]
		body: it.vals[1]
		hash: it.vals[2]
	})
}

pub fn (r &SqliteIndexRepository) enqueue_model_job(path string, task string) ! {
	db := r.db
	job := ModelJobRow{
		path:       path
		task:       task
		status:     'queued'
		attempts:   0
		updated_at: time.now().unix()
	}
	sql db {
		upsert job into ModelJobRow
	}!
}

// Insert a queued job only if no row exists yet for (path, task), preserving
// attempts/status across retries so failing files reach attempts >= 3.
pub fn (r &SqliteIndexRepository) ensure_model_job(path string, task string) ! {
	now := time.now().unix().str()
	r.db.exec_param_many("INSERT OR IGNORE INTO model_jobs(path, task, status, attempts, updated_at) VALUES(?1, ?2, 'queued', 0, CAST(?3 AS INTEGER))",
		[path, task, now])!
}

pub fn (r &SqliteIndexRepository) delete_model_job(path string, task string) ! {
	r.db.exec_param_many('DELETE FROM model_jobs WHERE path = ?1 AND task = ?2', [path, task])!
}

@[manualfree]
pub fn (r &SqliteIndexRepository) load_pending_job_paths(task string) !map[string]bool {
	raw_db := C.dsearch_sql_raw_db(r.vec_conn)
	if raw_db != unsafe { nil } {
		st := C.dsearch_sql_prepare(raw_db, c"SELECT path FROM model_jobs WHERE task = ?1 AND status IN ('queued', 'processing') AND attempts < 3")
		if st != unsafe { nil } {
			defer {
				C.dsearch_sql_finalize(st)
			}
			C.dsearch_sql_bind_text(st, 1, &char(task.str), task.len)
			mut out := map[string]bool{}
			for C.dsearch_sql_step_row(st) != 0 {
				p := sql_col_str(st, 0)
				if p.len > 0 {
					out[p] = true
				}
			}
			return out
		}
	}
	rows := r.db.exec_param("SELECT path FROM model_jobs WHERE task = ?1 AND status IN ('queued', 'processing') AND attempts < 3",
		task)!
	mut out := map[string]bool{}
	for row in rows {
		if row.vals.len > 0 {
			out[row.vals[0]] = true
		}
	}
	return out
}

@[manualfree]
pub fn (r &SqliteIndexRepository) load_failed_job_paths(task string) !map[string]bool {
	raw_db := C.dsearch_sql_raw_db(r.vec_conn)
	if raw_db != unsafe { nil } {
		st := C.dsearch_sql_prepare(raw_db, c"SELECT path FROM model_jobs WHERE task = ?1 AND (status = 'failed' OR attempts >= 3)")
		if st != unsafe { nil } {
			defer {
				C.dsearch_sql_finalize(st)
			}
			C.dsearch_sql_bind_text(st, 1, &char(task.str), task.len)
			mut out := map[string]bool{}
			for C.dsearch_sql_step_row(st) != 0 {
				p := sql_col_str(st, 0)
				if p.len > 0 {
					out[p] = true
				}
			}
			return out
		}
	}
	rows := r.db.exec_param("SELECT path FROM model_jobs WHERE task = ?1 AND (status = 'failed' OR attempts >= 3)",
		task)!
	mut out := map[string]bool{}
	for row in rows {
		if row.vals.len > 0 {
			out[row.vals[0]] = true
		}
	}
	return out
}

@[manualfree]
pub fn (r &SqliteIndexRepository) load_all_queued_job_paths() ![]string {
	raw_db := C.dsearch_sql_raw_db(r.vec_conn)
	if raw_db != unsafe { nil } {
		st := C.dsearch_sql_prepare(raw_db, c"SELECT DISTINCT path FROM model_jobs WHERE status IN ('queued', 'processing')")
		if st != unsafe { nil } {
			defer {
				C.dsearch_sql_finalize(st)
			}
			mut out := []string{}
			for C.dsearch_sql_step_row(st) != 0 {
				p := sql_col_str(st, 0)
				if p.len > 0 {
					out << p
				}
			}
			return out
		}
	}
	rows := r.db.exec("SELECT DISTINCT path FROM model_jobs WHERE status IN ('queued', 'processing')")!
	mut out := []string{cap: rows.len}
	for row in rows {
		if row.vals.len > 0 {
			out << row.vals[0]
		}
	}
	return out
}

pub struct PendingWorkSummary {
pub:
	pdf_pending         int
	image_pending       int
	text_embed_pending  int
	image_embed_pending int
}

pub fn (p PendingWorkSummary) total() int {
	return p.pdf_pending + p.image_pending + p.text_embed_pending + p.image_embed_pending
}

// Lightweight one-shot queue inspection for the thin daemon: opens SQLite via C API,
// runs count queries with zero V allocations, and closes immediately.
@[manualfree]
pub fn query_pending_work(db_path string, text_model_id string) PendingWorkSummary {
	if !os.is_file(db_path) {
		return PendingWorkSummary{}
	}
	mut pdf_p, mut img_p, mut text_e, mut img_e := 0, 0, 0, 0
	C.dsearch_sql_pending_counts(&char(db_path.str), &char(text_model_id.str), &pdf_p, &img_p,
		&text_e, &img_e)
	return PendingWorkSummary{
		pdf_pending:         pdf_p
		image_pending:       img_p
		text_embed_pending:  text_e
		image_embed_pending: img_e
	}
}

pub fn (r &SqliteIndexRepository) claim_model_job(path string, task string) !bool {
	db := r.db
	now := time.now().unix()
	sql db {
		update ModelJobRow set status = 'processing', attempts = attempts + 1, updated_at = now
		where path == path && task == task && status != 'done' && attempts < 3
	}!
	return db.get_affected_rows_count() > 0
}

pub fn (r &SqliteIndexRepository) complete_model_job(path string, task string) ! {
	db := r.db
	now := time.now().unix()
	sql db {
		update ModelJobRow set status = 'done', updated_at = now where path == path && task == task
	}!
}

pub fn (r &SqliteIndexRepository) fail_model_job(path string, task string) ! {
	mut db := r.db
	now := time.now().unix()
	mut tx := orm.begin(mut db)!
	mut committed := false
	defer {
		if !committed {
			tx.rollback() or {}
		}
	}
	sql tx {
		update ModelJobRow set status = 'failed', updated_at = now
		where path == path && task == task && attempts >= 3
		update ModelJobRow set status = 'queued', updated_at = now
		where path == path && task == task && attempts < 3
	}!
	tx.commit()!
	committed = true
}

pub fn (r &SqliteIndexRepository) touch_file_mtime(path string, mtime i64) ! {
	db := r.db
	sql db {
		update FileRow set mtime = mtime where path == path
		update ImageCacheRow set mtime = mtime where path == path
	}!
}

pub fn (r &SqliteIndexRepository) recover_interrupted_jobs() !int {
	db := r.db
	now := time.now().unix()
	sql db {
		update ModelJobRow set status = 'queued', updated_at = now where status == 'processing'
	}!
	return db.get_affected_rows_count()
}

pub fn (r &SqliteIndexRepository) model_job_pending(path string, task string) !bool {
	db := r.db
	return (sql db {
		select count from ModelJobRow
		where path == path && task == task && (status == 'queued' || status == 'processing') && attempts < 3
	}!) > 0
}

pub fn (r &SqliteIndexRepository) compact_db() !int {
	r.db.exec('DELETE FROM files_fts WHERE path NOT IN (SELECT path FROM files);')!
	r.db.exec('DELETE FROM embedding_vectors WHERE path NOT IN (SELECT path FROM files);')!
	converted := C.dsearch_vec_quantize_legacy(&char(r.db_path.str))
	r.db.exec("INSERT INTO files_fts(files_fts) VALUES('optimize');") or {}
	r.db.exec("INSERT INTO pdf_pages_fts(pdf_pages_fts) VALUES('optimize');") or {}
	r.db.exec("INSERT INTO pdf_pages_trigram(pdf_pages_trigram) VALUES('optimize');") or {}
	r.db.exec('PRAGMA auto_vacuum = INCREMENTAL;')!
	r.db.exec('VACUUM;')!
	r.db.exec('PRAGMA wal_checkpoint(TRUNCATE);') or {}
	return converted
}

pub fn (r &SqliteIndexRepository) all_indexed_paths() ![]IndexedPathRow {
	db := r.db
	rows := sql db {
		select path, is_dir from FileRow order by path
	}!
	return rows.map(IndexedPathRow{
		path:   it.path
		is_dir: it.is_dir != 0
	})
}

pub fn (r &SqliteIndexRepository) load_page_ocr_cache(path string) !map[int]fs.ExtractedPage {
	rows := r.db.exec_param('SELECT page_no, page_hash, body, preview_path FROM pdf_pages WHERE path = ?1',
		path)!
	mut out := map[int]fs.ExtractedPage{}
	for row in rows {
		if row.vals.len >= 4 {
			pno := row.vals[0].int()
			out[pno] = fs.ExtractedPage{
				page_no:   pno
				page_hash: row.vals[1]
				body:      row.vals[2]
				preview:   row.vals[3]
			}
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) remove_prefix(target string) !int {
	clean := target.trim_right('/')
	if clean.len == 0 {
		return 0
	}
	mut db := r.db
	db.begin()!
	defer {
		db.rollback() or {}
	}
	mut affected := 0
	for tbl in indexed_tables {
		db.exec_param("DELETE FROM ${tbl} WHERE path = ?1 OR path LIKE ?1 || '/%'", clean)!
		if tbl == 'files' {
			affected += db.get_affected_rows_count()
		}
	}
	db.commit()!
	db.exec('PRAGMA incremental_vacuum(200);') or {}
	return affected
}

pub fn (r &SqliteIndexRepository) stats() !domain.IndexStats {
	if !os.is_file(r.db_path) {
		return domain.IndexStats{}
	}
	db := r.db
	return domain.IndexStats{
		indexed_files:  sql db {
			select count from FileRow
		}!
		indexed_images: sql db {
			select count from ImageCacheRow
		}!
		ocr_images:     db.q_int('SELECT COUNT(*) FROM image_cache WHERE LENGTH(TRIM(ocr_text)) > 0')!
		db_bytes:       u64(os.file_size(r.db_path))
	}
}
