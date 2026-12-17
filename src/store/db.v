module store

import db.sqlite
import os

#include <sqlite3.h>
#include "@VMODROOT/src/store/vec_search.h"
#include "@VMODROOT/src/store/fast_sql.h"

pub struct C.sqlite3 {}
pub struct C.sqlite3_stmt {}

pub struct C.DsearchVecHitC {
	path       &char = unsafe { nil }
	page_no    int
	snippet    &char = unsafe { nil }
	sim        f32
	mtime      i64
	size       u64
	is_dir     int
	entry_kind &char = unsafe { nil }
}

fn C.dsearch_vec_open(path &char) &C.sqlite3
fn C.dsearch_vec_close(db &C.sqlite3)
fn C.dsearch_vec_search(db &C.sqlite3, q &f32, q_len int, model_id &char, modality &char, min_sim f32, limit int, out &C.DsearchVecHitC) int
fn C.dsearch_vec_free_hits(hits &C.DsearchVecHitC, count int)
fn C.dsearch_vec_quantize_legacy(db_path &char) int

fn C.dsearch_sql_raw_db(vec_handle &C.sqlite3) &C.sqlite3
fn C.dsearch_sql_prepare(db &C.sqlite3, query &char) &C.sqlite3_stmt
fn C.dsearch_sql_bind_text(st &C.sqlite3_stmt, idx int, s &char, len int)
fn C.dsearch_sql_bind_int64(st &C.sqlite3_stmt, idx int, v i64)
fn C.dsearch_sql_step_row(st &C.sqlite3_stmt) int
fn C.dsearch_sql_col_text(st &C.sqlite3_stmt, col int) &char
fn C.dsearch_sql_col_bytes(st &C.sqlite3_stmt, col int) int
fn C.dsearch_sql_col_int64(st &C.sqlite3_stmt, col int) i64
fn C.dsearch_sql_col_int(st &C.sqlite3_stmt, col int) int
fn C.dsearch_sql_finalize(st &C.sqlite3_stmt)
fn C.dsearch_sql_pending_counts(db_path &char, text_model_id &char, out_pdf &int, out_img &int, out_text_emb &int, out_img_emb &int)

@[inline]
fn sql_col_str(st &C.sqlite3_stmt, col int) string {
	n := C.dsearch_sql_col_bytes(st, col)
	if n <= 0 {
		return ''
	}
	p := C.dsearch_sql_col_text(st, col)
	return unsafe { tos(&u8(p), n).clone() }
}

pub fn open_db(path string) !sqlite.DB {
	mut db := sqlite.connect(path)!
	db.busy_timeout(15_000)
	db.synchronization_mode(.normal)!
	// Keep private page cache lean (4MB); rely on OS page cache instead of giant mmap RSS bloat.
	db.exec('PRAGMA cache_size=-4000;')!
	db.exec('PRAGMA temp_store=MEMORY;')!
	return db
}

@[heap]
pub struct SqliteIndexRepository {
pub:
	db_path   string
	read_only bool
pub mut:
	db       sqlite.DB
	vec_conn &C.sqlite3 = unsafe { nil }
}

pub fn open_repo(db_path string) !SqliteIndexRepository {
	parent := os.dir(db_path)
	if parent.len > 0 {
		os.mkdir_all(parent)!
	}
	mut db := open_db(db_path)!
	init_schema(mut db)!
	return SqliteIndexRepository{
		db_path:  db_path
		db:       db
		vec_conn: C.dsearch_vec_open(&char(db_path.str))
	}
}

pub fn open_repo_readonly(db_path string) !SqliteIndexRepository {
	if !os.is_file(db_path) {
		return open_repo(db_path)
	}
	mut db := sqlite.connect(db_path)!
	db.busy_timeout(5_000)
	db.exec('PRAGMA query_only=ON;')!
	db.exec('PRAGMA cache_size=-4000;')!
	db.exec('PRAGMA temp_store=MEMORY;')!
	return SqliteIndexRepository{
		db_path:   db_path
		read_only: true
		db:        db
		vec_conn:  C.dsearch_vec_open(&char(db_path.str))
	}
}

pub fn (mut r SqliteIndexRepository) close() {
	if r.vec_conn != unsafe { nil } {
		C.dsearch_vec_close(r.vec_conn)
		r.vec_conn = unsafe { nil }
	}
	r.db.close() or {}
}
