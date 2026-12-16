module store

import db.sqlite
import os

#include <sqlite3.h>
#include "@VMODROOT/src/store/vec_search.h"

pub struct C.sqlite3 {}

pub struct C.DsearchVecHitC {
	path    &char
	page_no int
	snippet &char
	sim     f32
}

fn C.dsearch_vec_open(path &char) &C.sqlite3
fn C.dsearch_vec_close(db &C.sqlite3)
fn C.dsearch_vec_search(db &C.sqlite3, q &f32, q_len int, model_id &char, modality &char, min_sim f32, limit int, out &C.DsearchVecHitC) int
fn C.dsearch_vec_free_hits(hits &C.DsearchVecHitC, count int)
fn C.dsearch_vec_quantize_legacy(db_path &char) int

pub fn open_db(path string) !sqlite.DB {
	mut db := sqlite.connect(path)!
	db.busy_timeout(15_000)
	db.synchronization_mode(.normal)!
	// OS mmap shares the 49MB DB across processes; keep private page cache lean (4MB).
	db.exec('PRAGMA cache_size=-4000;')!
	db.exec('PRAGMA mmap_size=268435456;')!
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
	db.exec('PRAGMA mmap_size=268435456;')!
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
	if !r.read_only {
		r.db.exec('PRAGMA optimize;') or {}
	}
	r.db.close() or {}
}
