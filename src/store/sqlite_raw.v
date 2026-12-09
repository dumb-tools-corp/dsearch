module store

import os

#pkgconfig sqlite3
#include <sqlite3.h>

pub struct C.sqlite3 {}

pub struct C.sqlite3_stmt {}

fn C.sqlite3_open(filename &char, ppDb &&C.sqlite3) int
fn C.sqlite3_close(db &C.sqlite3) int
fn C.sqlite3_busy_timeout(db &C.sqlite3, ms int) int
fn C.sqlite3_exec(db &C.sqlite3, stmt_sql &char, cb voidptr, arg voidptr, errmsg &&char) int
fn C.sqlite3_free(ptr voidptr)
fn C.sqlite3_errmsg(db &C.sqlite3) &char
fn C.sqlite3_changes(db &C.sqlite3) int
fn C.sqlite3_prepare_v2(db &C.sqlite3, zSql &char, nByte int, ppStmt &&C.sqlite3_stmt, pzTail &&char) int
fn C.sqlite3_step(stmt &C.sqlite3_stmt) int
fn C.sqlite3_reset(stmt &C.sqlite3_stmt) int
fn C.sqlite3_clear_bindings(stmt &C.sqlite3_stmt) int
fn C.sqlite3_finalize(stmt &C.sqlite3_stmt) int
fn C.sqlite3_bind_null(stmt &C.sqlite3_stmt, idx int) int
fn C.sqlite3_bind_int(stmt &C.sqlite3_stmt, idx int, v int) int
fn C.sqlite3_bind_int64(stmt &C.sqlite3_stmt, idx int, v i64) int
fn C.sqlite3_bind_double(stmt &C.sqlite3_stmt, idx int, v f64) int
fn C.sqlite3_bind_text(stmt &C.sqlite3_stmt, idx int, s &char, n int, dtor voidptr) int
fn C.sqlite3_bind_blob(stmt &C.sqlite3_stmt, idx int, data voidptr, n int, dtor voidptr) int
fn C.sqlite3_column_type(stmt &C.sqlite3_stmt, col int) int
fn C.sqlite3_column_int(stmt &C.sqlite3_stmt, col int) int
fn C.sqlite3_column_int64(stmt &C.sqlite3_stmt, col int) i64
fn C.sqlite3_column_double(stmt &C.sqlite3_stmt, col int) f64
fn C.sqlite3_column_text(stmt &C.sqlite3_stmt, col int) &u8
fn C.sqlite3_column_blob(stmt &C.sqlite3_stmt, col int) voidptr
fn C.sqlite3_column_bytes(stmt &C.sqlite3_stmt, col int) int

const sqlite_ok = 0
const sqlite_row = 100
const sqlite_done = 101
const sqlite_null = 5

fn sqlite_transient() voidptr {
	return unsafe { voidptr(i64(-1)) }
}

pub struct RawConn {
pub mut:
	ptr &C.sqlite3 = unsafe { nil }
}

pub struct RawStmt {
pub mut:
	ptr &C.sqlite3_stmt = unsafe { nil }
}

pub fn open_conn(path string) !RawConn {
	mut ptr := &C.sqlite3(unsafe { nil })
	rc := C.sqlite3_open(&char(path.str), &ptr)
	if rc != sqlite_ok || ptr == unsafe { nil } {
		msg := if ptr != unsafe { nil } {
			unsafe { cstring_to_vstring(C.sqlite3_errmsg(ptr)) }
		} else {
			'sqlite3_open failed (${rc})'
		}
		if ptr != unsafe { nil } {
			C.sqlite3_close(ptr)
		}
		return error(msg)
	}
	C.sqlite3_busy_timeout(ptr, 15_000)
	mut conn := RawConn{
		ptr: ptr
	}
	conn.exec_batch('PRAGMA synchronous=NORMAL; PRAGMA cache_size=-2000; PRAGMA temp_store=FILE;')!
	return conn
}

pub fn (mut c RawConn) close() {
	if c.ptr != unsafe { nil } {
		C.sqlite3_close(c.ptr)
		c.ptr = unsafe { nil }
	}
}

pub fn (c &RawConn) errmsg() string {
	return unsafe { cstring_to_vstring(C.sqlite3_errmsg(c.ptr)) }
}

pub fn (c &RawConn) changes() int {
	return C.sqlite3_changes(c.ptr)
}

pub fn (c &RawConn) exec_batch(stmt_sql string) ! {
	mut err_ptr := &char(unsafe { nil })
	rc := C.sqlite3_exec(c.ptr, &char(stmt_sql.str), unsafe { nil }, unsafe { nil }, &err_ptr)
	if rc != sqlite_ok {
		msg := if err_ptr != unsafe { nil } {
			s := unsafe { cstring_to_vstring(err_ptr) }
			C.sqlite3_free(err_ptr)
			s
		} else {
			c.errmsg()
		}
		return error('SQLite error: ${msg}')
	}
}

pub fn (c &RawConn) prepare(stmt_sql string) !RawStmt {
	mut stmt := &C.sqlite3_stmt(unsafe { nil })
	rc := C.sqlite3_prepare_v2(c.ptr, &char(stmt_sql.str), stmt_sql.len, &stmt, unsafe { nil })
	if rc != sqlite_ok || stmt == unsafe { nil } {
		return error('SQLite prepare error: ${c.errmsg()} (sql=${stmt_sql})')
	}
	return RawStmt{
		ptr: stmt
	}
}

pub fn (mut s RawStmt) finalize() {
	if s.ptr != unsafe { nil } {
		C.sqlite3_finalize(s.ptr)
		s.ptr = unsafe { nil }
	}
}

pub fn (s &RawStmt) reset() {
	C.sqlite3_reset(s.ptr)
	C.sqlite3_clear_bindings(s.ptr)
}

pub fn (s &RawStmt) bind_null(idx int) {
	C.sqlite3_bind_null(s.ptr, idx)
}

pub fn (s &RawStmt) bind_int(idx int, v int) {
	C.sqlite3_bind_int(s.ptr, idx, v)
}

pub fn (s &RawStmt) bind_i64(idx int, v i64) {
	C.sqlite3_bind_int64(s.ptr, idx, v)
}

pub fn (s &RawStmt) bind_f64(idx int, v f64) {
	C.sqlite3_bind_double(s.ptr, idx, v)
}

pub fn (s &RawStmt) bind_text(idx int, v string) {
	C.sqlite3_bind_text(s.ptr, idx, &char(v.str), v.len, sqlite_transient())
}

pub fn (s &RawStmt) bind_blob(idx int, data []u8) {
	C.sqlite3_bind_blob(s.ptr, idx, data.data, data.len, sqlite_transient())
}

pub fn (s &RawStmt) step() int {
	return C.sqlite3_step(s.ptr)
}

pub fn (s &RawStmt) exec(conn &RawConn) ! {
	rc := s.step()
	if rc != sqlite_done && rc != sqlite_row {
		return error('SQLite step error: ${conn.errmsg()}')
	}
}

pub fn (s &RawStmt) is_null(col int) bool {
	return C.sqlite3_column_type(s.ptr, col) == sqlite_null
}

pub fn (s &RawStmt) col_int(col int) int {
	return C.sqlite3_column_int(s.ptr, col)
}

pub fn (s &RawStmt) col_i64(col int) i64 {
	return C.sqlite3_column_int64(s.ptr, col)
}

pub fn (s &RawStmt) col_f64(col int) f64 {
	return C.sqlite3_column_double(s.ptr, col)
}

pub fn (s &RawStmt) col_text(col int) string {
	if s.is_null(col) {
		return ''
	}
	ptr := C.sqlite3_column_text(s.ptr, col)
	if ptr == unsafe { nil } {
		return ''
	}
	n := C.sqlite3_column_bytes(s.ptr, col)
	if n <= 0 {
		return ''
	}
	return unsafe { ptr.vstring_with_len(n).clone() }
}

pub fn (s &RawStmt) col_blob_ptr(col int) (voidptr, int) {
	if s.is_null(col) {
		return unsafe { nil }, 0
	}
	ptr := C.sqlite3_column_blob(s.ptr, col)
	n := C.sqlite3_column_bytes(s.ptr, col)
	return ptr, n
}

pub fn (c &RawConn) query_i64(stmt_sql string) !i64 {
	mut st := c.prepare(stmt_sql)!
	defer {
		st.finalize()
	}
	if st.step() == sqlite_row {
		return st.col_i64(0)
	}
	return 0
}

pub fn (c &RawConn) query_text(stmt_sql string) !string {
	mut st := c.prepare(stmt_sql)!
	defer {
		st.finalize()
	}
	if st.step() == sqlite_row {
		return st.col_text(0)
	}
	return ''
}

pub struct SqliteIndexRepository {
pub:
	db_path string
}

pub fn open_repo(db_path string) !SqliteIndexRepository {
	parent := os.dir(db_path)
	if parent.len > 0 {
		os.mkdir_all(parent)!
	}
	repo := SqliteIndexRepository{
		db_path: db_path
	}
	mut conn := repo.connect()!
	defer {
		conn.close()
	}
	init_schema(&conn)!
	return repo
}

pub fn (r &SqliteIndexRepository) connect() !RawConn {
	return open_conn(r.db_path)
}
