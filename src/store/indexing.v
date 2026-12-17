module store

import encoding.binary
import math
import orm
import os
import domain
import fs

// pdf_pages_fts and pdf_pages_trigram are external-content FTS5 tables synced by SQLite triggers.
const indexed_tables = ['files', 'files_fts', 'files_trigram', 'image_cache', 'pdf_pages',
	'embedding_vectors', 'model_jobs']

pub struct UpsertDocItem {
pub:
	entry        domain.FileEntry
	title        string
	body         string
	has_body     bool
	content_hash string
}

pub struct BatchEmbeddingDoc {
pub:
	path   string
	chunks []domain.EmbeddedChunk
	hash   string
}

pub struct FileRecordMeta {
pub:
	mtime        i64
	size         u64
	has_body     bool
	content_hash string
	pinned       bool
	entry_kind   string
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

pub struct ImageCacheMeta {
pub mut:
	mtime   i64
	size    u64
	has_ocr bool
}

// SQ8 scalar quantization: 4-byte f32 scale + dims x int8_t (4x smaller than f32).
fn encode_sq8(vec []f32) ![]u8 {
	if vec.len == 0 {
		return error('embedding vector is empty')
	}
	mut max_abs := f32(0.0)
	for v in vec {
		if math.is_nan(f64(v)) || math.is_inf(f64(v), 0) {
			return error('embedding vector contains non-finite value')
		}
		a := if v < 0 { -v } else { v }
		if a > max_abs {
			max_abs = a
		}
	}
	scale := if max_abs > 1e-12 { max_abs / f32(127.0) } else { f32(1.0) }
	inv := f32(1.0) / scale
	mut bytes := []u8{len: 4 + vec.len}
	binary.little_endian_put_u32(mut bytes[0..4], math.f32_bits(scale))
	for i, v in vec {
		q := int(math.round(f64(v * inv)))
		clamped := if q < -127 { -127 } else if q > 127 { 127 } else { q }
		bytes[4 + i] = u8(i8(clamped))
	}
	return bytes
}

@[manualfree]
pub fn (r &SqliteIndexRepository) load_file_records() !map[string]FileRecordMeta {
	mut out := map[string]FileRecordMeta{}
	raw_db := C.dsearch_sql_raw_db(r.vec_conn)
	st := C.dsearch_sql_prepare(raw_db, c'SELECT path, mtime, size, has_body, content_hash, pinned, entry_kind FROM files')
	if st == unsafe { nil } {
		return out
	}
	defer {
		C.dsearch_sql_finalize(st)
	}
	for C.dsearch_sql_step_row(st) != 0 {
		path := sql_col_str(st, 0)
		sz := C.dsearch_sql_col_int64(st, 2)
		out[path] = FileRecordMeta{
			mtime:        C.dsearch_sql_col_int64(st, 1)
			size:         if sz > 0 { u64(sz) } else { u64(0) }
			has_body:     C.dsearch_sql_col_int(st, 3) != 0
			content_hash: sql_col_str(st, 4)
			pinned:       C.dsearch_sql_col_int(st, 5) != 0
			entry_kind:   sql_col_str(st, 6)
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) upsert_content_hash(path string, hash string, size u64, mtime i64) ! {
	r.db.exec_param_many('UPDATE files SET content_hash = ?1, size = CAST(?2 AS INTEGER), mtime = CAST(?3 AS INTEGER) WHERE path = ?4',
		[hash, i64(size).str(), mtime.str(), path])!
}

@[manualfree]
pub fn (r &SqliteIndexRepository) load_image_cache_meta() !map[string]ImageCacheMeta {
	mut out := map[string]ImageCacheMeta{}
	raw_db := C.dsearch_sql_raw_db(r.vec_conn)
	st := C.dsearch_sql_prepare(raw_db, c'SELECT path, mtime, size, LENGTH(TRIM(ocr_text)) > 0 FROM image_cache')
	if st == unsafe { nil } {
		return out
	}
	defer {
		C.dsearch_sql_finalize(st)
	}
	for C.dsearch_sql_step_row(st) != 0 {
		path := sql_col_str(st, 0)
		sz := C.dsearch_sql_col_int64(st, 2)
		out[path] = ImageCacheMeta{
			mtime:   C.dsearch_sql_col_int64(st, 1)
			size:    if sz > 0 { u64(sz) } else { u64(0) }
			has_ocr: C.dsearch_sql_col_int(st, 3) != 0
		}
	}
	return out
}

@[manualfree]
pub fn (r &SqliteIndexRepository) load_image_cache_entry(path string) ?domain.CachedImage {
	raw_db := C.dsearch_sql_raw_db(r.vec_conn)
	st := C.dsearch_sql_prepare(raw_db, c'SELECT mtime, size, ocr_text, meta_text, tags_text, caption_text FROM image_cache WHERE path = ?1 LIMIT 1')
	if st == unsafe { nil } {
		return none
	}
	defer {
		C.dsearch_sql_finalize(st)
	}
	C.dsearch_sql_bind_text(st, 1, &char(path.str), path.len)
	if C.dsearch_sql_step_row(st) == 0 {
		return none
	}
	sz := C.dsearch_sql_col_int64(st, 1)
	return domain.CachedImage{
		path:         path
		mtime:        C.dsearch_sql_col_int64(st, 0)
		size:         if sz > 0 { u64(sz) } else { u64(0) }
		ocr_text:     sql_col_str(st, 2)
		meta_text:    sql_col_str(st, 3)
		tags_text:    sql_col_str(st, 4)
		caption_text: sql_col_str(st, 5)
	}
}

@[manualfree]
pub fn (r &SqliteIndexRepository) load_image_cache() !map[string]domain.CachedImage {
	mut out := map[string]domain.CachedImage{}
	raw_db := C.dsearch_sql_raw_db(r.vec_conn)
	st := C.dsearch_sql_prepare(raw_db, c'SELECT path, mtime, size, ocr_text, meta_text, tags_text, caption_text FROM image_cache')
	if st == unsafe { nil } {
		return out
	}
	defer {
		C.dsearch_sql_finalize(st)
	}
	for C.dsearch_sql_step_row(st) != 0 {
		path := sql_col_str(st, 0)
		sz := C.dsearch_sql_col_int64(st, 2)
		out[path] = domain.CachedImage{
			path:         path
			mtime:        C.dsearch_sql_col_int64(st, 1)
			size:         if sz > 0 { u64(sz) } else { u64(0) }
			ocr_text:     sql_col_str(st, 3)
			meta_text:    sql_col_str(st, 4)
			tags_text:    sql_col_str(st, 5)
			caption_text: sql_col_str(st, 6)
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) upsert_image_cache(img &domain.CachedImage) ! {
	db := r.db
	row := ImageCacheRow{
		path:         img.path
		mtime:        img.mtime
		size:         i64(img.size)
		ocr_text:     img.ocr_text
		meta_text:    img.meta_text
		tags_text:    img.tags_text
		caption_text: img.caption_text
	}
	sql db {
		upsert row into ImageCacheRow
	}!
}

@[manualfree]
pub fn (r &SqliteIndexRepository) find_by_inode(dev u64, ino u64) !string {
	raw_db := C.dsearch_sql_raw_db(r.vec_conn)
	st := C.dsearch_sql_prepare(raw_db, c'SELECT path FROM files WHERE dev = ?1 AND ino = ?2 LIMIT 1')
	if st == unsafe { nil } {
		return ''
	}
	defer {
		C.dsearch_sql_finalize(st)
	}
	C.dsearch_sql_bind_int64(st, 1, i64(dev))
	C.dsearch_sql_bind_int64(st, 2, i64(ino))
	return if C.dsearch_sql_step_row(st) != 0 { sql_col_str(st, 0) } else { '' }
}

pub fn (r &SqliteIndexRepository) upsert_document(entry &domain.FileEntry, title string, body string, has_body bool, content_hash string) ! {
	r.upsert_documents_batch([
		UpsertDocItem{
			entry:        *entry
			title:        title
			body:         body
			has_body:     has_body
			content_hash: content_hash
		},
	])!
}

pub fn (r &SqliteIndexRepository) upsert_documents_batch(items []UpsertDocItem) ! {
	if items.len == 0 {
		return
	}
	mut db := r.db
	mut tx := orm.begin(mut db)!
	mut committed := false
	defer {
		if !committed {
			tx.rollback() or {}
		}
	}
	for item in items {
		target_path := item.entry.path
		enriched := domain.enrich_index_text(item.body)
		fts_row := FileFtsRow{
			path:  target_path
			title: item.title
			body:  enriched
		}
		tri_row := FileTrigramRow{
			path:  target_path
			title: item.title
			body:  enriched
		}
		file_row := FileRow{
			path:         target_path
			name_lower:   os.base(target_path).to_lower()
			mtime:        item.entry.mtime
			size:         i64(item.entry.size)
			is_dir:       if item.entry.is_dir { 1 } else { 0 }
			dev:          i64(item.entry.dev)
			ino:          i64(item.entry.ino)
			has_body:     if item.has_body { 1 } else { 0 }
			content_hash: item.content_hash
			pinned:       if item.entry.pinned { 1 } else { 0 }
			entry_kind:   item.entry.entry_kind
		}
		sql tx {
			delete from FileFtsRow where path == target_path
			insert fts_row into FileFtsRow
			delete from FileTrigramRow where path == target_path
			insert tri_row into FileTrigramRow
			upsert file_row into FileRow
		}!
	}
	tx.commit()!
	committed = true
}

pub fn (r &SqliteIndexRepository) replace_pdf_pages(path string, pages []fs.ExtractedPage, hash string) ! {
	mut db := r.db
	mut tx := orm.begin(mut db)!
	mut committed := false
	defer {
		if !committed {
			tx.rollback() or {}
		}
	}
	sql tx {
		delete from PdfPageRow where path == path
	}!
	for start := 0; start < pages.len; start += 200 {
		end := if start + 200 < pages.len { start + 200 } else { pages.len }
		mut batch := []PdfPageRow{cap: end - start}
		for p in pages[start..end] {
			batch << PdfPageRow{
				path:         path
				page_no:      p.page_no
				content_hash: hash
				page_hash:    p.page_hash
				body:         domain.enrich_index_text(p.body)
				preview_path: p.preview
			}
		}
		sql tx {
			insert batch into PdfPageRow
		}!
	}
	tx.commit()!
	committed = true
}

pub fn (r &SqliteIndexRepository) load_pdf_pages_text(path string) ![]fs.ExtractedPage {
	db := r.db
	rows := sql db {
		select page_no, body, preview_path from PdfPageRow where path == path order by page_no
	}!
	return rows.map(fs.ExtractedPage{
		page_no: it.page_no
		body:    it.body
		preview: it.preview_path
	})
}

pub fn (r &SqliteIndexRepository) upsert_embedding_chunk(path string, model_id string, modality string, chunk_id i64, page_no int, snippet string, vec []f32, hash string) ! {
	bytes := encode_sq8(vec)!
	page_str := if page_no > 0 { page_no.str() } else { '' }
	r.db.exec_param_many("INSERT INTO embedding_vectors
		(path,model_id,modality,chunk_id,page_no,snippet,dimensions,vector,content_hash,updated_at)
		VALUES(?1,?2,?3,CAST(?4 AS INTEGER),CAST(NULLIF(?5,'') AS INTEGER),?6,CAST(?7 AS INTEGER),unhex(?8),?9,unixepoch())
		ON CONFLICT(path,model_id,modality,chunk_id) DO UPDATE SET
		page_no=excluded.page_no, snippet=excluded.snippet, dimensions=excluded.dimensions,
		vector=excluded.vector, content_hash=excluded.content_hash, updated_at=unixepoch()",
		[path, model_id, modality, chunk_id.str(), page_str, snippet, vec.len.str(), bytes.hex(), hash])!
}

pub fn (r &SqliteIndexRepository) upsert_embedding(path string, model_id string, modality string, vec []f32, hash string) ! {
	r.upsert_embedding_chunk(path, model_id, modality, 0, 0, '', vec, hash)!
}

pub fn (r &SqliteIndexRepository) replace_text_embeddings(path string, model_id string, modality string, chunks []domain.EmbeddedChunk, hash string) ! {
	if chunks.len == 0 {
		return error('cannot store zero embedding chunks')
	}
	r.replace_text_embeddings_batch(model_id, modality, [
		BatchEmbeddingDoc{
			path:   path
			chunks: chunks
			hash:   hash
		},
	])!
}

pub fn (r &SqliteIndexRepository) replace_text_embeddings_batch(model_id string, modality string, docs []BatchEmbeddingDoc) ! {
	if docs.len == 0 {
		return
	}
	mut db := r.db
	db.begin()!
	defer {
		db.rollback() or {}
	}
	for doc in docs {
		if doc.chunks.len == 0 {
			continue
		}
		p := doc.path
		sql db {
			delete from EmbeddingVectorRow where path == p && model_id == model_id && modality == modality
		}!
		for chunk in doc.chunks {
			r.upsert_embedding_chunk(doc.path, model_id, modality, chunk.chunk_index, chunk.page_no,
				chunk.snippet, chunk.vector, doc.hash)!
		}
	}
	db.commit()!
}

pub fn (r &SqliteIndexRepository) rename_path(old_path string, new_path string, is_dir bool) !int {
	mut db := r.db
	db.begin()!
	defer {
		db.rollback() or {}
	}
	mut affected := 0
	if is_dir {
		clean_old := old_path.trim_right('/')
		clean_new := new_path.trim_right('/')
		prefix_start := (clean_old.runes().len + 1).str()
		for tbl in indexed_tables {
			db.exec_param("DELETE FROM ${tbl} WHERE path = ?1 OR (path >= ?1 || '/' AND path < ?1 || '0')",
				clean_new)!
			db.exec_param_many("UPDATE ${tbl} SET path = ?1 || substr(path, CAST(?2 AS INTEGER)) WHERE path = ?3 OR (path >= ?3 || '/' AND path < ?3 || '0')",
				[clean_new, prefix_start, clean_old])!
			if tbl == 'files' {
				affected += db.get_affected_rows_count()
			}
		}
		db.exec_param_many('UPDATE files SET name_lower = ?1 WHERE path = ?2',
			[os.base(clean_new).to_lower(), clean_new])!
	} else {
		for tbl in indexed_tables {
			db.exec_param('DELETE FROM ${tbl} WHERE path = ?1', new_path)!
			db.exec_param_many('UPDATE ${tbl} SET path = ?1 WHERE path = ?2', [new_path, old_path])!
			if tbl == 'files' {
				affected += db.get_affected_rows_count()
			}
		}
		db.exec_param_many('UPDATE files SET mtime = -1, name_lower = ?1 WHERE path = ?2',
			[os.base(new_path).to_lower(), new_path])!
	}
	db.commit()!
	return affected
}

pub fn (r &SqliteIndexRepository) remove_paths(paths []string) ! {
	if paths.len == 0 {
		return
	}
	mut db := r.db
	db.begin()!
	defer {
		db.rollback() or {}
	}
	for start := 0; start < paths.len; start += 500 {
		end := if start + 500 < paths.len { start + 500 } else { paths.len }
		batch := paths[start..end]
		placeholders := []string{len: batch.len, init: '?${index + 1}'}.join(',')
		for tbl in indexed_tables {
			db.exec_param_many('DELETE FROM ${tbl} WHERE path IN (${placeholders})', batch)!
		}
	}
	db.commit()!
	db.exec('PRAGMA incremental_vacuum(200);') or {}
}
