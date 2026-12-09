module store

import db.sqlite
import os

pub fn open_db(path string) !sqlite.DB {
	mut db := sqlite.connect(path)!
	db.busy_timeout(15_000)
	db.synchronization_mode(.normal)!
	db.exec('PRAGMA cache_size=-2000;')!
	db.exec('PRAGMA temp_store=FILE;')!
	return db
}

fn exec_statements(db &sqlite.DB, stmts []string) ! {
	for stmt in stmts {
		trimmed := stmt.trim_space()
		if trimmed.len > 0 {
			db.exec(trimmed)!
		}
	}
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
	mut db := repo.connect()!
	defer {
		db.close() or {}
	}
	init_schema(mut db)!
	return repo
}

pub fn (r &SqliteIndexRepository) connect() !sqlite.DB {
	return open_db(r.db_path)
}
