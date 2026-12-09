module store

import encoding.binary
import math
import os
import domain
import fs

const indexed_tables = ['files', 'inode_map', 'files_fts', 'doc_terms', 'term_postings',
	'doc_meta', 'image_cache', 'content_hashes', 'pdf_pages', 'pdf_pages_fts', 'pdf_pages_trigram',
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
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('SELECT path, mtime, size FROM files')!
	defer {
		st.finalize()
	}
	mut out := map[string]FileRecordMeta{}
	for st.step() == sqlite_row {
		p := st.col_text(0)
		mt := st.col_i64(1)
		sz := st.col_i64(2)
		out[p] = FileRecordMeta{
			mtime: mt
			size: if sz > 0 { u64(sz) } else { u64(0) }
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) load_content_hashes() !map[string]string {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('SELECT path, content_hash FROM content_hashes')!
	defer {
		st.finalize()
	}
	mut out := map[string]string{}
	for st.step() == sqlite_row {
		out[st.col_text(0)] = st.col_text(1)
	}
	return out
}

pub fn (r &SqliteIndexRepository) upsert_content_hash(path string, hash string, size u64, mtime i64) ! {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('INSERT INTO content_hashes(path,content_hash,size,mtime) VALUES(?1,?2,?3,?4)
		ON CONFLICT(path) DO UPDATE SET content_hash=excluded.content_hash,size=excluded.size,mtime=excluded.mtime')!
	defer {
		st.finalize()
	}
	st.bind_text(1, path)
	st.bind_text(2, hash)
	st.bind_i64(3, i64(size))
	st.bind_i64(4, mtime)
	st.exec(&conn)!
}

pub fn (r &SqliteIndexRepository) load_image_cache() !map[string]domain.CachedImage {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('SELECT path, mtime, size, ocr_text, caption_text FROM image_cache')!
	defer {
		st.finalize()
	}
	mut out := map[string]domain.CachedImage{}
	for st.step() == sqlite_row {
		p := st.col_text(0)
		sz := st.col_i64(2)
		out[p] = domain.CachedImage{
			path: p
			mtime: st.col_i64(1)
			size: if sz > 0 { u64(sz) } else { u64(0) }
			ocr_text: st.col_text(3)
			caption_text: st.col_text(4)
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) upsert_image_cache(img &domain.CachedImage) ! {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('INSERT OR REPLACE INTO image_cache (path, mtime, size, ocr_text, caption_text)
		VALUES (?1, ?2, ?3, ?4, ?5)')!
	defer {
		st.finalize()
	}
	st.bind_text(1, img.path)
	st.bind_i64(2, img.mtime)
	st.bind_i64(3, i64(img.size))
	st.bind_text(4, img.ocr_text)
	st.bind_text(5, img.caption_text)
	st.exec(&conn)!
}

pub fn (r &SqliteIndexRepository) load_doc_has_body() !map[string]bool {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('SELECT path, has_body FROM doc_meta')!
	defer {
		st.finalize()
	}
	mut out := map[string]bool{}
	for st.step() == sqlite_row {
		out[st.col_text(0)] = st.col_i64(1) != 0
	}
	return out
}

pub fn (r &SqliteIndexRepository) find_by_inode(dev u64, ino u64) !string {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('SELECT path FROM inode_map WHERE dev = ?1 AND ino = ?2 LIMIT 1')!
	defer {
		st.finalize()
	}
	st.bind_i64(1, i64(dev))
	st.bind_i64(2, i64(ino))
	if st.step() == sqlite_row {
		return st.col_text(0)
	}
	return ''
}

pub fn (r &SqliteIndexRepository) upsert_document(entry &domain.FileEntry, title string, body string, has_body bool, terms []domain.TermWeight) ! {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	conn.exec_batch('BEGIN;')!
	mut ok := false
	defer {
		if !ok {
			conn.exec_batch('ROLLBACK;') or {}
		}
	}

	mut d_fts := conn.prepare('DELETE FROM files_fts WHERE path = ?1')!
	d_fts.bind_text(1, entry.path)
	d_fts.exec(&conn)!
	d_fts.finalize()

	mut i_fts := conn.prepare('INSERT INTO files_fts (path, title, body) VALUES (?1, ?2, ?3)')!
	i_fts.bind_text(1, entry.path)
	i_fts.bind_text(2, title)
	i_fts.bind_text(3, body)
	i_fts.exec(&conn)!
	i_fts.finalize()

	mut d_terms := conn.prepare('DELETE FROM doc_terms WHERE path = ?1')!
	d_terms.bind_text(1, entry.path)
	d_terms.exec(&conn)!
	d_terms.finalize()

	mut i_terms := conn.prepare('INSERT INTO doc_terms (path, term, tf_w) VALUES (?1, ?2, ?3)')!
	for t in terms {
		i_terms.reset()
		i_terms.bind_text(1, entry.path)
		i_terms.bind_text(2, t.term)
		i_terms.bind_f64(3, t.weight)
		i_terms.exec(&conn)!
	}
	i_terms.finalize()

	mut i_meta := conn.prepare('INSERT OR REPLACE INTO doc_meta (path, has_body) VALUES (?1, ?2)')!
	i_meta.bind_text(1, entry.path)
	i_meta.bind_int(2, if has_body { 1 } else { 0 })
	i_meta.exec(&conn)!
	i_meta.finalize()

	mut i_file := conn.prepare('INSERT OR REPLACE INTO files (path, mtime, size, is_dir) VALUES (?1, ?2, ?3, ?4)')!
	i_file.bind_text(1, entry.path)
	i_file.bind_i64(2, entry.mtime)
	i_file.bind_i64(3, i64(entry.size))
	i_file.bind_int(4, if entry.is_dir { 1 } else { 0 })
	i_file.exec(&conn)!
	i_file.finalize()

	if entry.ino != 0 {
		mut i_ino := conn.prepare('INSERT OR REPLACE INTO inode_map (path, dev, ino) VALUES (?1, ?2, ?3)')!
		i_ino.bind_text(1, entry.path)
		i_ino.bind_i64(2, i64(entry.dev))
		i_ino.bind_i64(3, i64(entry.ino))
		i_ino.exec(&conn)!
		i_ino.finalize()
	}

	conn.exec_batch('COMMIT;')!
	ok = true
}

pub fn (r &SqliteIndexRepository) replace_pdf_pages(path string, pages []fs.ExtractedPage, hash string) ! {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	conn.exec_batch('BEGIN;')!
	mut ok := false
	defer {
		if !ok {
			conn.exec_batch('ROLLBACK;') or {}
		}
	}
	for tbl in ['pdf_pages', 'pdf_pages_fts', 'pdf_pages_trigram'] {
		mut d := conn.prepare('DELETE FROM ${tbl} WHERE path = ?1')!
		d.bind_text(1, path)
		d.exec(&conn)!
		d.finalize()
	}
	mut ip := conn.prepare('INSERT INTO pdf_pages(path,page_no,content_hash,body,preview_path) VALUES(?1,?2,?3,?4,?5)')!
	mut ifts := conn.prepare('INSERT INTO pdf_pages_fts(path,page_no,body) VALUES(?1,?2,?3)')!
	mut itri := conn.prepare('INSERT INTO pdf_pages_trigram(path,page_no,body) VALUES(?1,?2,?3)')!
	for p in pages {
		ip.reset()
		ip.bind_text(1, path)
		ip.bind_int(2, p.page_no)
		ip.bind_text(3, hash)
		ip.bind_text(4, p.body)
		ip.bind_text(5, p.preview)
		ip.exec(&conn)!

		ifts.reset()
		ifts.bind_text(1, path)
		ifts.bind_int(2, p.page_no)
		ifts.bind_text(3, p.body)
		ifts.exec(&conn)!

		if p.body.trim_space().len > 0 {
			itri.reset()
			itri.bind_text(1, path)
			itri.bind_int(2, p.page_no)
			itri.bind_text(3, p.body)
			itri.exec(&conn)!
		}
	}
	ip.finalize()
	ifts.finalize()
	itri.finalize()
	conn.exec_batch('COMMIT;')!
	ok = true
}

pub fn (r &SqliteIndexRepository) load_pdf_pages_text(path string) ![]fs.ExtractedPage {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('SELECT page_no, body, preview_path FROM pdf_pages WHERE path = ?1 ORDER BY page_no')!
	defer {
		st.finalize()
	}
	st.bind_text(1, path)
	mut out := []fs.ExtractedPage{}
	for st.step() == sqlite_row {
		out << fs.ExtractedPage{
			page_no: st.col_int(0)
			body: st.col_text(1)
			preview: st.col_text(2)
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) upsert_embedding(path string, model_id string, modality string, vec []f32, hash string) ! {
	bytes := encode_f32_le(vec)!
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('INSERT INTO embedding_vectors
		(path,model_id,modality,chunk_id,page_no,snippet,dimensions,vector,content_hash)
		VALUES(?1,?2,?3,0,NULL,\'\',?4,?5,?6)
		ON CONFLICT(path,model_id,modality,chunk_id) DO UPDATE SET
		dimensions=excluded.dimensions, vector=excluded.vector,
		content_hash=excluded.content_hash, updated_at=unixepoch()')!
	defer {
		st.finalize()
	}
	st.bind_text(1, path)
	st.bind_text(2, model_id)
	st.bind_text(3, modality)
	st.bind_int(4, vec.len)
	st.bind_blob(5, bytes)
	st.bind_text(6, hash)
	st.exec(&conn)!
}

pub fn (r &SqliteIndexRepository) replace_text_embeddings(path string, model_id string, modality string, chunks []domain.EmbeddedChunk, hash string) ! {
	if chunks.len == 0 {
		return error('cannot store zero embedding chunks')
	}
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	conn.exec_batch('BEGIN;')!
	mut ok := false
	defer {
		if !ok {
			conn.exec_batch('ROLLBACK;') or {}
		}
	}
	mut del := conn.prepare('DELETE FROM embedding_vectors WHERE path=?1 AND model_id=?2 AND modality=?3')!
	del.bind_text(1, path)
	del.bind_text(2, model_id)
	del.bind_text(3, modality)
	del.exec(&conn)!
	del.finalize()

	mut ins := conn.prepare('INSERT INTO embedding_vectors
		(path,model_id,modality,chunk_id,page_no,snippet,dimensions,vector,content_hash)
		VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9)')!
	for chunk in chunks {
		bytes := encode_f32_le(chunk.vector)!
		ins.reset()
		ins.bind_text(1, path)
		ins.bind_text(2, model_id)
		ins.bind_text(3, modality)
		ins.bind_i64(4, chunk.chunk_index)
		if chunk.page_no > 0 {
			ins.bind_int(5, chunk.page_no)
		} else {
			ins.bind_null(5)
		}
		ins.bind_text(6, chunk.snippet)
		ins.bind_int(7, chunk.vector.len)
		ins.bind_blob(8, bytes)
		ins.bind_text(9, hash)
		ins.exec(&conn)!
	}
	ins.finalize()
	conn.exec_batch('COMMIT;')!
	ok = true
}

pub fn (r &SqliteIndexRepository) has_embedding(path string, model_id string, modality string) !bool {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('SELECT EXISTS(SELECT 1 FROM embedding_vectors WHERE path=?1 AND model_id=?2 AND modality=?3)')!
	defer {
		st.finalize()
	}
	st.bind_text(1, path)
	st.bind_text(2, model_id)
	st.bind_text(3, modality)
	if st.step() == sqlite_row {
		return st.col_i64(0) != 0
	}
	return false
}

pub fn (r &SqliteIndexRepository) load_embedded_paths(model_id string, modality string) !map[string]bool {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('SELECT DISTINCT path FROM embedding_vectors WHERE model_id=?1 AND modality=?2')!
	defer {
		st.finalize()
	}
	st.bind_text(1, model_id)
	st.bind_text(2, modality)
	mut out := map[string]bool{}
	for st.step() == sqlite_row {
		out[st.col_text(0)] = true
	}
	return out
}

pub fn (r &SqliteIndexRepository) load_embedding_batch(after_path string, limit int) ![]EmbedBatchItem {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('SELECT f.path, files_fts.body, COALESCE(content_hashes.content_hash, \'\')
		FROM files f
		JOIN files_fts ON files_fts.path = f.path
		LEFT JOIN content_hashes ON content_hashes.path = f.path
		WHERE f.is_dir = 0 AND f.path > ?1 AND LENGTH(TRIM(files_fts.body)) > 0
		ORDER BY f.path LIMIT ?2')!
	defer {
		st.finalize()
	}
	st.bind_text(1, after_path)
	st.bind_int(2, if limit > 0 { limit } else { 1 })
	mut out := []EmbedBatchItem{}
	for st.step() == sqlite_row {
		out << EmbedBatchItem{
			path: st.col_text(0)
			body: st.col_text(1)
			hash: st.col_text(2)
		}
	}
	return out
}

pub fn (r &SqliteIndexRepository) enqueue_model_job(path string, task string) ! {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('INSERT INTO model_jobs(path,task,status,attempts,updated_at)
		VALUES(?1,?2,\'queued\',0,unixepoch())
		ON CONFLICT(path,task) DO UPDATE SET status=\'queued\',attempts=0,updated_at=unixepoch()')!
	defer {
		st.finalize()
	}
	st.bind_text(1, path)
	st.bind_text(2, task)
	st.exec(&conn)!
}

pub fn (r &SqliteIndexRepository) claim_model_job(path string, task string) !bool {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('UPDATE model_jobs SET status=\'processing\', attempts=attempts+1, updated_at=unixepoch()
		WHERE path=?1 AND task=?2 AND status!=\'done\' AND attempts < 3')!
	defer {
		st.finalize()
	}
	st.bind_text(1, path)
	st.bind_text(2, task)
	st.exec(&conn)!
	return conn.changes() > 0
}

pub fn (r &SqliteIndexRepository) complete_model_job(path string, task string) ! {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('UPDATE model_jobs SET status=\'done\', updated_at=unixepoch() WHERE path=?1 AND task=?2')!
	defer {
		st.finalize()
	}
	st.bind_text(1, path)
	st.bind_text(2, task)
	st.exec(&conn)!
}

pub fn (r &SqliteIndexRepository) fail_model_job(path string, task string) ! {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('UPDATE model_jobs SET status=CASE WHEN attempts >= 3 THEN \'failed\' ELSE \'queued\' END, updated_at=unixepoch()
		WHERE path=?1 AND task=?2')!
	defer {
		st.finalize()
	}
	st.bind_text(1, path)
	st.bind_text(2, task)
	st.exec(&conn)!
}

pub fn (r &SqliteIndexRepository) model_job_pending(path string, task string) !bool {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('SELECT EXISTS(SELECT 1 FROM model_jobs WHERE path=?1 AND task=?2 AND status IN (\'queued\',\'processing\') AND attempts < 3)')!
	defer {
		st.finalize()
	}
	st.bind_text(1, path)
	st.bind_text(2, task)
	if st.step() == sqlite_row {
		return st.col_i64(0) != 0
	}
	return false
}

pub fn (r &SqliteIndexRepository) record_worker_metric(task string, duration_ms u64, rss_bytes u64, items int) ! {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('INSERT INTO worker_metrics(task,duration_ms,rss_bytes,items) VALUES(?1,?2,?3,?4)')!
	defer {
		st.finalize()
	}
	st.bind_text(1, task)
	st.bind_i64(2, i64(duration_ms))
	st.bind_i64(3, i64(rss_bytes))
	st.bind_int(4, items)
	st.exec(&conn)!
}

pub fn (r &SqliteIndexRepository) rename_path(old_path string, new_path string, is_dir bool) !int {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	conn.exec_batch('BEGIN;')!
	mut ok := false
	defer {
		if !ok {
			conn.exec_batch('ROLLBACK;') or {}
		}
	}
	mut affected := 0
	if is_dir {
		prefix_start := i64(old_path.runes().len + 1)
		for tbl in indexed_tables {
			mut d2 := conn.prepare('DELETE FROM ${tbl} WHERE path = ?1 OR path LIKE ?1 || \'/%\'')!
			d2.bind_text(1, new_path)
			d2.exec(&conn)!
			d2.finalize()

			mut u := conn.prepare('UPDATE ${tbl} SET path = ?1 || substr(path, ?2) WHERE path = ?3 OR path LIKE ?3 || \'/%\'')!
			u.bind_text(1, new_path)
			u.bind_i64(2, prefix_start)
			u.bind_text(3, old_path)
			u.exec(&conn)!
			if tbl == 'files' {
				affected += conn.changes()
			}
			u.finalize()
		}
	} else {
		for tbl in indexed_tables {
			mut d := conn.prepare('DELETE FROM ${tbl} WHERE path = ?1')!
			d.bind_text(1, new_path)
			d.exec(&conn)!
			d.finalize()

			mut u := conn.prepare('UPDATE ${tbl} SET path = ?1 WHERE path = ?2')!
			u.bind_text(1, new_path)
			u.bind_text(2, old_path)
			u.exec(&conn)!
			if tbl == 'files' {
				affected += conn.changes()
			}
			u.finalize()
		}
		mut m := conn.prepare('UPDATE files SET mtime = -1 WHERE path = ?1')!
		m.bind_text(1, new_path)
		m.exec(&conn)!
		m.finalize()
	}
	conn.exec_batch('COMMIT;')!
	ok = true
	return affected
}

pub fn (r &SqliteIndexRepository) delete_path(target string, is_dir bool) !int {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	conn.exec_batch('BEGIN;')!
	mut ok := false
	defer {
		if !ok {
			conn.exec_batch('ROLLBACK;') or {}
		}
	}
	mut deleted := 0
	for tbl in indexed_tables {
		del_sql := if is_dir {
			'DELETE FROM ${tbl} WHERE path = ?1 OR path LIKE ?1 || \'/%\''
		} else {
			'DELETE FROM ${tbl} WHERE path = ?1'
		}
		mut d := conn.prepare(del_sql)!
		d.bind_text(1, target)
		d.exec(&conn)!
		if tbl == 'files' {
			deleted += conn.changes()
		}
		d.finalize()
	}
	conn.exec_batch('COMMIT;')!
	ok = true
	if deleted > 0 {
		r.rebuild_sparse_index_if_needed(true)!
	}
	return deleted
}

pub fn (r &SqliteIndexRepository) remove_paths(paths []string) ! {
	if paths.len == 0 {
		return
	}
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	conn.exec_batch('BEGIN;')!
	mut ok := false
	defer {
		if !ok {
			conn.exec_batch('ROLLBACK;') or {}
		}
	}
	for tbl in indexed_tables {
		mut d := conn.prepare('DELETE FROM ${tbl} WHERE path = ?1')!
		for p in paths {
			d.reset()
			d.bind_text(1, p)
			d.exec(&conn)!
		}
		d.finalize()
	}
	conn.exec_batch('COMMIT;')!
	ok = true
	r.rebuild_sparse_index_if_needed(true)!
}

pub fn (r &SqliteIndexRepository) rebuild_sparse_index_if_needed(force bool) ! {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	postings := conn.query_i64('SELECT COUNT(*) FROM term_postings')!
	files_cnt := conn.query_i64('SELECT COUNT(*) FROM files')!
	if !(force || (files_cnt > 0 && postings == 0)) {
		return
	}
	total_docs := int(conn.query_i64('SELECT COUNT(*) FROM doc_meta')!)
	if total_docs == 0 {
		conn.exec_batch('DELETE FROM idf_stats; DELETE FROM term_postings;')!
		return
	}

	mut has_body_map := map[string]bool{}
	mut st_m := conn.prepare('SELECT path, has_body FROM doc_meta')!
	for st_m.step() == sqlite_row {
		has_body_map[st_m.col_text(0)] = st_m.col_i64(1) != 0
	}
	st_m.finalize()

	mut idf_map := map[string]f64{}
	mut st_df := conn.prepare('SELECT term, COUNT(*) FROM doc_terms GROUP BY term')!
	for st_df.step() == sqlite_row {
		term := st_df.col_text(0)
		df := st_df.col_int(1)
		idf_map[term] = domain.compute_idf(total_docs, df)
	}
	st_df.finalize()

	conn.exec_batch('BEGIN;')!
	mut ok := false
	defer {
		if !ok {
			conn.exec_batch('ROLLBACK;') or {}
		}
	}
	conn.exec_batch('DELETE FROM idf_stats; DELETE FROM term_postings;')!

	mut ins_idf := conn.prepare('INSERT INTO idf_stats (term, idf) VALUES (?1, ?2)')!
	for term, idf in idf_map {
		ins_idf.reset()
		ins_idf.bind_text(1, term)
		ins_idf.bind_f64(2, idf)
		ins_idf.exec(&conn)!
	}
	ins_idf.finalize()

	mut sel := conn.prepare('SELECT path, term, tf_w FROM doc_terms ORDER BY path')!
	mut ins_p := conn.prepare('INSERT INTO term_postings (term, path, weight) VALUES (?1, ?2, ?3)')!
	mut cur_path := ''
	mut cur_items := []domain.TermWeight{}
	for sel.step() == sqlite_row {
		p := sel.col_text(0)
		t := sel.col_text(1)
		tf_w := sel.col_f64(2)
		if cur_path.len > 0 && cur_path != p {
			hb := has_body_map[cur_path]
			for item in domain.normalize_doc_weights(cur_items, hb) {
				ins_p.reset()
				ins_p.bind_text(1, item.term)
				ins_p.bind_text(2, cur_path)
				ins_p.bind_f64(3, item.weight)
				ins_p.exec(&conn)!
			}
			cur_items.clear()
		}
		cur_path = p
		idf := idf_map[t] or { 1.0 }
		cur_items << domain.TermWeight{
			term: t
			weight: tf_w * idf
		}
	}
	if cur_path.len > 0 && cur_items.len > 0 {
		hb := has_body_map[cur_path]
		for item in domain.normalize_doc_weights(cur_items, hb) {
			ins_p.reset()
			ins_p.bind_text(1, item.term)
			ins_p.bind_text(2, cur_path)
			ins_p.bind_f64(3, item.weight)
			ins_p.exec(&conn)!
		}
	}
	sel.finalize()
	ins_p.finalize()
	conn.exec_batch('COMMIT;')!
	ok = true
}

pub fn (r &SqliteIndexRepository) all_indexed_paths() ![]IndexedPathRow {
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	mut st := conn.prepare('SELECT path, is_dir FROM files ORDER BY path')!
	defer {
		st.finalize()
	}
	mut out := []IndexedPathRow{}
	for st.step() == sqlite_row {
		out << IndexedPathRow{
			path: st.col_text(0)
			is_dir: st.col_i64(1) != 0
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
	mut conn := r.connect()!
	defer {
		conn.close()
	}
	return domain.IndexStats{
		indexed_files: int(conn.query_i64('SELECT COUNT(*) FROM files')!)
		indexed_images: int(conn.query_i64('SELECT COUNT(*) FROM image_cache')!)
		captioned_images: int(conn.query_i64('SELECT COUNT(*) FROM image_cache WHERE LENGTH(TRIM(caption_text)) > 0')!)
		ocr_images: int(conn.query_i64('SELECT COUNT(*) FROM image_cache WHERE LENGTH(TRIM(ocr_text)) > 0')!)
		image_sync_running: image_sync_running
		posting_rows: int(conn.query_i64('SELECT COUNT(*) FROM term_postings')!)
		idf_terms: int(conn.query_i64('SELECT COUNT(*) FROM idf_stats')!)
		db_bytes: u64(os.file_size(r.db_path))
	}
}
