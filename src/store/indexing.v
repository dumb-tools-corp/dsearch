module store

import encoding.binary
import math
import orm
import os
import time
import domain
import fs

const indexed_tables = ['files', 'inode_map', 'files_fts', 'doc_terms', 'term_postings', 'doc_meta',
	'image_cache', 'content_hashes', 'pdf_pages', 'pdf_pages_fts', 'pdf_pages_trigram',
	'embedding_vectors', 'model_jobs']

pub struct FileRecordMeta {
pub:
	mtime i64
	size  u64
}

pub struct EmbedBatchItem {
pub:
	path string
	body string
	hash string
}

pub struct IndexedPathRow {
pub:
	path   string
	is_dir bool
}

fn encode_f32_le(vec []f32) ![]u8 {
	if vec.len == 0 {
		return error('embedding vector is empty')
	}
	mut bytes := []u8{len: vec.len * 4}
	for i, v in vec {
		if math.is_nan(f64(v)) || math.is_inf(f64(v), 0) {
			return error('embedding vector contains non-finite value')
		}
		bits := math.f32_bits(v)
		binary.little_endian_put_u32(mut bytes[i * 4..i * 4 + 4], bits)
	}
	return bytes
}

pub fn (r &SqliteIndexRepository) load_file_records() !map[string]FileRecordMeta {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	rows := sql db {
		select path, mtime, size from FileRow
	}!
	mut out := map[string]FileRecordMeta{}
	for row in rows {
		out[row.path] = FileRecordMeta{
			mtime: row.mtime
			size:  if row.size > 0 { u64(row.size) } else { u64(0) }
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) load_content_hashes() !map[string]string {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	rows := sql db {
		select path, content_hash from ContentHashRow
	}!
	mut out := map[string]string{}
	for row in rows {
		out[row.path] = row.content_hash
	}
	return out
}

pub fn (r &SqliteIndexRepository) upsert_content_hash(path string, hash string, size u64, mtime i64) ! {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	row := ContentHashRow{
		path:         path
		content_hash: hash
		size:         i64(size)
		mtime:        mtime
	}
	sql db {
		upsert row into ContentHashRow
	}!
}

pub struct ImageCacheMeta {
pub mut:
	path     string
	mtime    i64
	size     u64
	has_text bool
}

pub fn (r &SqliteIndexRepository) load_image_cache_meta() !map[string]ImageCacheMeta {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	rows := db.exec('SELECT path, mtime, size,
		CASE WHEN LENGTH(TRIM(caption_text)) > 0 OR LENGTH(TRIM(ocr_text)) > 0 THEN 1 ELSE 0 END
		FROM image_cache')!
	mut out := map[string]ImageCacheMeta{}
	for row in rows {
		if row.vals.len < 4 {
			continue
		}
		sz := row.vals[2].i64()
		out[row.vals[0]] = ImageCacheMeta{
			path:     row.vals[0]
			mtime:    row.vals[1].i64()
			size:     if sz > 0 { u64(sz) } else { u64(0) }
			has_text: row.vals[3].int() != 0
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) load_image_cache_entry(path string) ?domain.CachedImage {
	mut db := r.connect() or { return none }
	defer {
		db.close() or {}
	}
	rows := sql db {
		select from ImageCacheRow where path == path limit 1
	} or { return none }
	if rows.len == 0 {
		return none
	}
	row := rows[0]
	return domain.CachedImage{
		path:         row.path
		mtime:        row.mtime
		size:         if row.size > 0 { u64(row.size) } else { u64(0) }
		ocr_text:     row.ocr_text
		caption_text: row.caption_text
	}
}

pub fn (r &SqliteIndexRepository) load_image_cache() !map[string]domain.CachedImage {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	rows := sql db {
		select from ImageCacheRow
	}!
	mut out := map[string]domain.CachedImage{}
	for row in rows {
		out[row.path] = domain.CachedImage{
			path:         row.path
			mtime:        row.mtime
			size:         if row.size > 0 { u64(row.size) } else { u64(0) }
			ocr_text:     row.ocr_text
			caption_text: row.caption_text
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) upsert_image_cache(img &domain.CachedImage) ! {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	row := ImageCacheRow{
		path:         img.path
		mtime:        img.mtime
		size:         i64(img.size)
		ocr_text:     img.ocr_text
		caption_text: img.caption_text
	}
	sql db {
		upsert row into ImageCacheRow
	}!
}

pub fn (r &SqliteIndexRepository) load_doc_has_body() !map[string]bool {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	rows := sql db {
		select from DocMetaRow
	}!
	mut out := map[string]bool{}
	for row in rows {
		out[row.path] = row.has_body != 0
	}
	return out
}

pub fn (r &SqliteIndexRepository) find_by_inode(dev u64, ino u64) !string {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	dev_i := i64(dev)
	ino_i := i64(ino)
	rows := sql db {
		select path from InodeMapRow where dev == dev_i && ino == ino_i limit 1
	}!
	if rows.len > 0 {
		return rows[0].path
	}
	return ''
}

pub fn (r &SqliteIndexRepository) upsert_document(entry &domain.FileEntry, title string, body string, has_body bool, terms []domain.TermWeight) ! {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	mut tx := orm.begin(mut db)!
	mut committed := false
	defer {
		if !committed {
			tx.rollback() or {}
		}
	}

	target_path := entry.path
	fts_row := FileFtsRow{
		path:  target_path
		title: title
		body:  body
	}
	sql tx {
		delete from FileFtsRow where path == target_path
		insert fts_row into FileFtsRow
		delete from DocTermRow where path == target_path
	}!

	if terms.len > 0 {
		mut batch := []DocTermRow{cap: 500}
		for t in terms {
			batch << DocTermRow{
				path: target_path
				term: t.term
				tf_w: t.weight
			}
			if batch.len >= 500 {
				sql tx {
					insert batch into DocTermRow
				}!
				batch.clear()
			}
		}
		if batch.len > 0 {
			sql tx {
				insert batch into DocTermRow
			}!
		}
	}

	meta_row := DocMetaRow{
		path:     target_path
		has_body: if has_body { 1 } else { 0 }
	}
	file_row := FileRow{
		path:   target_path
		mtime:  entry.mtime
		size:   i64(entry.size)
		is_dir: if entry.is_dir { 1 } else { 0 }
	}
	sql tx {
		upsert meta_row into DocMetaRow
		upsert file_row into FileRow
	}!

	if entry.ino != 0 {
		ino_row := InodeMapRow{
			path: target_path
			dev:  i64(entry.dev)
			ino:  i64(entry.ino)
		}
		sql tx {
			upsert ino_row into InodeMapRow
		}!
	}

	tx.commit()!
	committed = true
}

pub fn (r &SqliteIndexRepository) replace_pdf_pages(path string, pages []fs.ExtractedPage, hash string) ! {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	mut tx := orm.begin(mut db)!
	mut committed := false
	defer {
		if !committed {
			tx.rollback() or {}
		}
	}

	sql tx {
		delete from PdfPageRow where path == path
		delete from PdfPageFtsRow where path == path
		delete from PdfPageTrigramRow where path == path
	}!

	if pages.len > 0 {
		mut page_batch := []PdfPageRow{cap: 200}
		mut fts_batch := []PdfPageFtsRow{cap: 200}
		mut tri_batch := []PdfPageTrigramRow{cap: 200}
		for p in pages {
			page_batch << PdfPageRow{
				path:         path
				page_no:      p.page_no
				content_hash: hash
				body:         p.body
				preview_path: p.preview
			}
			fts_batch << PdfPageFtsRow{
				path:    path
				page_no: p.page_no
				body:    p.body
			}
			if p.body.trim_space().len > 0 {
				tri_batch << PdfPageTrigramRow{
					path:    path
					page_no: p.page_no
					body:    p.body
				}
			}
			if page_batch.len >= 200 {
				sql tx {
					insert page_batch into PdfPageRow
					insert fts_batch into PdfPageFtsRow
				}!
				page_batch.clear()
				fts_batch.clear()
				if tri_batch.len > 0 {
					sql tx {
						insert tri_batch into PdfPageTrigramRow
					}!
					tri_batch.clear()
				}
			}
		}
		if page_batch.len > 0 {
			sql tx {
				insert page_batch into PdfPageRow
				insert fts_batch into PdfPageFtsRow
			}!
		}
		if tri_batch.len > 0 {
			sql tx {
				insert tri_batch into PdfPageTrigramRow
			}!
		}
	}

	tx.commit()!
	committed = true
}

pub fn (r &SqliteIndexRepository) load_pdf_pages_text(path string) ![]fs.ExtractedPage {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	rows := sql db {
		select page_no, body, preview_path from PdfPageRow where path == path order by page_no
	}!
	mut out := []fs.ExtractedPage{cap: rows.len}
	for row in rows {
		out << fs.ExtractedPage{
			page_no: row.page_no
			body:    row.body
			preview: row.preview_path
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) upsert_embedding(path string, model_id string, modality string, vec []f32, hash string) ! {
	bytes := encode_f32_le(vec)!
	vec_hex := bytes.hex()
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	db.exec_param_many("INSERT INTO embedding_vectors
		(path,model_id,modality,chunk_id,page_no,snippet,dimensions,vector,content_hash,updated_at)
		VALUES(?1,?2,?3,0,NULL,'',CAST(?4 AS INTEGER),unhex(?5),?6,unixepoch())
		ON CONFLICT(path,model_id,modality,chunk_id) DO UPDATE SET
		dimensions=excluded.dimensions, vector=excluded.vector,
		content_hash=excluded.content_hash, updated_at=unixepoch()",
		[path, model_id, modality, vec.len.str(), vec_hex, hash])!
}

pub fn (r &SqliteIndexRepository) replace_text_embeddings(path string, model_id string, modality string, chunks []domain.EmbeddedChunk, hash string) ! {
	if chunks.len == 0 {
		return error('cannot store zero embedding chunks')
	}
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	db.begin()!
	defer {
		db.rollback() or {}
	}
	sql db {
		delete from EmbeddingVectorRow where path == path && model_id == model_id && modality == modality
	}!
	for chunk in chunks {
		bytes := encode_f32_le(chunk.vector)!
		page_str := if chunk.page_no > 0 { chunk.page_no.str() } else { '' }
		db.exec_param_many("INSERT INTO embedding_vectors
			(path,model_id,modality,chunk_id,page_no,snippet,dimensions,vector,content_hash,updated_at)
			VALUES(?1,?2,?3,CAST(?4 AS INTEGER),CAST(NULLIF(?5,'') AS INTEGER),?6,CAST(?7 AS INTEGER),unhex(?8),?9,unixepoch())",
			[path, model_id, modality, chunk.chunk_index.str(), page_str, chunk.snippet,
				chunk.vector.len.str(), bytes.hex(), hash])!
	}
	db.commit()!
}

pub fn (r &SqliteIndexRepository) has_embedding(path string, model_id string, modality string) !bool {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	cnt := sql db {
		select count from EmbeddingVectorRow where path == path && model_id == model_id && modality == modality
	}!
	return cnt > 0
}

pub fn (r &SqliteIndexRepository) load_embedded_paths(model_id string, modality string) !map[string]bool {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	rows := db.exec_param_many('SELECT DISTINCT path FROM embedding_vectors WHERE model_id = ?1 AND modality = ?2',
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
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	lim := if limit > 0 { limit } else { 1 }
	rows := db.exec_param_many("SELECT f.path, files_fts.body, COALESCE(content_hashes.content_hash, '')
		FROM files f
		JOIN files_fts ON files_fts.path = f.path
		LEFT JOIN content_hashes ON content_hashes.path = f.path
		WHERE f.is_dir = 0 AND f.path > ?1 AND LENGTH(TRIM(files_fts.body)) > 0
		ORDER BY f.path LIMIT CAST(?2 AS INTEGER)",
		[after_path, lim.str()])!
	mut out := []EmbedBatchItem{cap: rows.len}
	for row in rows {
		out << EmbedBatchItem{
			path: row.vals[0]
			body: row.vals[1]
			hash: row.vals[2]
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) enqueue_model_job(path string, task string) ! {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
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

pub fn (r &SqliteIndexRepository) claim_model_job(path string, task string) !bool {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	now := time.now().unix()
	sql db {
		update ModelJobRow set status = 'processing', attempts = attempts + 1, updated_at = now
		where path == path && task == task && status != 'done' && attempts < 3
	}!
	return db.get_affected_rows_count() > 0
}

pub fn (r &SqliteIndexRepository) complete_model_job(path string, task string) ! {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	now := time.now().unix()
	sql db {
		update ModelJobRow set status = 'done', updated_at = now where path == path && task == task
	}!
}

pub fn (r &SqliteIndexRepository) fail_model_job(path string, task string) ! {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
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
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	sql db {
		update FileRow set mtime = mtime where path == path
		update ImageCacheRow set mtime = mtime where path == path
		update ContentHashRow set mtime = mtime where path == path
	}!
}

pub fn (r &SqliteIndexRepository) recover_interrupted_jobs() !int {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	now := time.now().unix()
	sql db {
		update ModelJobRow set status = 'queued', updated_at = now where status == 'processing'
	}!
	return db.get_affected_rows_count()
}

pub fn (r &SqliteIndexRepository) model_job_pending(path string, task string) !bool {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	cnt := sql db {
		select count from ModelJobRow
		where path == path && task == task && (status == 'queued' || status == 'processing') && attempts < 3
	}!
	return cnt > 0
}

pub fn (r &SqliteIndexRepository) record_worker_metric(task string, duration_ms u64, rss_bytes u64, items int) ! {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	metric := WorkerMetricRow{
		task:        task
		duration_ms: i64(duration_ms)
		rss_bytes:   i64(rss_bytes)
		items:       items
	}
	sql db {
		insert metric into WorkerMetricRow
	}!
	db.exec('DELETE FROM worker_metrics WHERE metric_id < (SELECT MAX(metric_id) - 500 FROM worker_metrics)') or {}
}

pub fn (r &SqliteIndexRepository) rename_path(old_path string, new_path string, is_dir bool) !int {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	db.begin()!
	defer {
		db.rollback() or {}
	}
	mut affected := 0
	if is_dir {
		prefix_start := i64(old_path.runes().len + 1)
		for tbl in indexed_tables {
			db.exec_param("DELETE FROM ${tbl} WHERE path = ?1 OR path LIKE ?1 || '/%'",
				new_path)!
			db.exec_param_many("UPDATE ${tbl} SET path = ?1 || substr(path, CAST(?2 AS INTEGER)) WHERE path = ?3 OR path LIKE ?3 || '/%'",
				[new_path, prefix_start.str(), old_path])!
			if tbl == 'files' {
				affected += db.get_affected_rows_count()
			}
		}
	} else {
		sql db {
			delete from FileRow where path == new_path
			update FileRow set path = new_path where path == old_path
		}!
		affected += db.get_affected_rows_count()
		sql db {
			delete from InodeMapRow where path == new_path
			update InodeMapRow set path = new_path where path == old_path
			delete from FileFtsRow where path == new_path
			update FileFtsRow set path = new_path where path == old_path
			delete from DocTermRow where path == new_path
			update DocTermRow set path = new_path where path == old_path
			delete from TermPostingRow where path == new_path
			update TermPostingRow set path = new_path where path == old_path
			delete from DocMetaRow where path == new_path
			update DocMetaRow set path = new_path where path == old_path
			delete from ImageCacheRow where path == new_path
			update ImageCacheRow set path = new_path where path == old_path
			delete from ContentHashRow where path == new_path
			update ContentHashRow set path = new_path where path == old_path
			delete from PdfPageRow where path == new_path
			update PdfPageRow set path = new_path where path == old_path
			delete from PdfPageFtsRow where path == new_path
			update PdfPageFtsRow set path = new_path where path == old_path
			delete from PdfPageTrigramRow where path == new_path
			update PdfPageTrigramRow set path = new_path where path == old_path
			delete from EmbeddingVectorRow where path == new_path
			update EmbeddingVectorRow set path = new_path where path == old_path
			delete from ModelJobRow where path == new_path
			update ModelJobRow set path = new_path where path == old_path
			update FileRow set mtime = -1 where path == new_path
		}!
	}
	db.commit()!
	return affected
}

pub fn (r &SqliteIndexRepository) delete_path(target string, is_dir bool) !int {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	db.begin()!
	defer {
		db.rollback() or {}
	}
	mut deleted := 0
	if is_dir {
		prefix := '${target}/%'
		sql db {
			delete from FileRow where path == target || path like prefix
		}!
		deleted += db.get_affected_rows_count()
		sql db {
			delete from InodeMapRow where path == target || path like prefix
			delete from FileFtsRow where path == target || path like prefix
			delete from DocTermRow where path == target || path like prefix
			delete from TermPostingRow where path == target || path like prefix
			delete from DocMetaRow where path == target || path like prefix
			delete from ImageCacheRow where path == target || path like prefix
			delete from ContentHashRow where path == target || path like prefix
			delete from PdfPageRow where path == target || path like prefix
			delete from PdfPageFtsRow where path == target || path like prefix
			delete from PdfPageTrigramRow where path == target || path like prefix
			delete from EmbeddingVectorRow where path == target || path like prefix
			delete from ModelJobRow where path == target || path like prefix
		}!
	} else {
		sql db {
			delete from FileRow where path == target
		}!
		deleted += db.get_affected_rows_count()
		sql db {
			delete from InodeMapRow where path == target
			delete from FileFtsRow where path == target
			delete from DocTermRow where path == target
			delete from TermPostingRow where path == target
			delete from DocMetaRow where path == target
			delete from ImageCacheRow where path == target
			delete from ContentHashRow where path == target
			delete from PdfPageRow where path == target
			delete from PdfPageFtsRow where path == target
			delete from PdfPageTrigramRow where path == target
			delete from EmbeddingVectorRow where path == target
			delete from ModelJobRow where path == target
		}!
	}
	db.commit()!
	if deleted > 0 {
		r.rebuild_sparse_index_if_needed(true)!
	}
	return deleted
}

pub fn (r &SqliteIndexRepository) remove_paths(paths []string) ! {
	if paths.len == 0 {
		return
	}
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	mut tx := orm.begin(mut db)!
	mut committed := false
	defer {
		if !committed {
			tx.rollback() or {}
		}
	}
	for start := 0; start < paths.len; start += 500 {
		end := if start + 500 < paths.len { start + 500 } else { paths.len }
		batch := paths[start..end].clone()
		sql tx {
			delete from FileRow where path in batch
			delete from InodeMapRow where path in batch
			delete from FileFtsRow where path in batch
			delete from DocTermRow where path in batch
			delete from TermPostingRow where path in batch
			delete from DocMetaRow where path in batch
			delete from ImageCacheRow where path in batch
			delete from ContentHashRow where path in batch
			delete from PdfPageRow where path in batch
			delete from PdfPageFtsRow where path in batch
			delete from PdfPageTrigramRow where path in batch
			delete from EmbeddingVectorRow where path in batch
			delete from ModelJobRow where path in batch
		}!
	}
	tx.commit()!
	committed = true
	r.rebuild_sparse_index_if_needed(true)!
}

pub fn (r &SqliteIndexRepository) rebuild_sparse_index_if_needed(force bool) ! {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	postings := sql db {
		select count from TermPostingRow
	}!
	files_cnt := sql db {
		select count from FileRow
	}!
	if !(force || (files_cnt > 0 && postings == 0)) {
		return
	}
	total_docs := sql db {
		select count from DocMetaRow
	}!
	if total_docs == 0 {
		db.exec('DELETE FROM idf_stats;')!
		db.exec('DELETE FROM term_postings;')!
		return
	}

	db.begin()!
	defer {
		db.rollback() or {}
	}
	db.exec('DELETE FROM idf_stats;')!
	db.exec('DELETE FROM term_postings;')!

	db.exec_param('INSERT INTO idf_stats (term, idf)
		SELECT term, ROUND(1.0 + ln((CAST(?1 AS REAL) + 1.0) / (COUNT(*) + 1.0)), 4)
		FROM doc_terms
		GROUP BY term',
		total_docs.str())!

	db.exec('WITH weighted AS (
			SELECT dt.path, dt.term, dt.tf_w * i.idf AS w
			FROM doc_terms dt
			JOIN idf_stats i ON i.term = dt.term
		),
		norms AS (
			SELECT w.path,
				MAX(sqrt(SUM(w.w * w.w)), CASE WHEN COALESCE(dm.has_body, 0) != 0 THEN 2.5 ELSE 7.0 END) AS norm
			FROM weighted w
			LEFT JOIN doc_meta dm ON dm.path = w.path
			GROUP BY w.path
		)
		INSERT INTO term_postings (term, path, weight)
		SELECT w.term, w.path, ROUND(w.w / n.norm, 5)
		FROM weighted w
		JOIN norms n ON n.path = w.path;')!

	db.commit()!
}

pub fn (r &SqliteIndexRepository) all_indexed_paths() ![]IndexedPathRow {
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	rows := sql db {
		select path, is_dir from FileRow order by path
	}!
	mut out := []IndexedPathRow{cap: rows.len}
	for row in rows {
		out << IndexedPathRow{
			path:   row.path
			is_dir: row.is_dir != 0
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) stats(image_sync_running bool) !domain.IndexStats {
	if !os.is_file(r.db_path) {
		return domain.IndexStats{
			image_sync_running: image_sync_running
		}
	}
	mut db := r.connect()!
	defer {
		db.close() or {}
	}
	return domain.IndexStats{
		indexed_files:      sql db {
			select count from FileRow
		}!
		indexed_images:     sql db {
			select count from ImageCacheRow
		}!
		captioned_images:   db.q_int('SELECT COUNT(*) FROM image_cache WHERE LENGTH(TRIM(caption_text)) > 0')!
		ocr_images:         db.q_int('SELECT COUNT(*) FROM image_cache WHERE LENGTH(TRIM(ocr_text)) > 0')!
		image_sync_running: image_sync_running
		posting_rows:       sql db {
			select count from TermPostingRow
		}!
		idf_terms:          sql db {
			select count from IdfStatRow
		}!
		db_bytes:           u64(os.file_size(r.db_path))
	}
}
