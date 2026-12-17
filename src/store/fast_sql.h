#ifndef DSEARCH_FAST_SQL_H
#define DSEARCH_FAST_SQL_H

#include <sqlite3.h>
#include <stdint.h>
#include "vec_search.h"

static inline sqlite3* dsearch_sql_raw_db(sqlite3* vec_handle) {
    if (!vec_handle) return NULL;
    return ((DsearchVecDb*)vec_handle)->db;
}

static inline sqlite3_stmt* dsearch_sql_prepare(sqlite3* db, const char* sql) {
    if (!db || !sql) return NULL;
    sqlite3_stmt* st = NULL;
    if (sqlite3_prepare_v2(db, sql, -1, &st, NULL) != SQLITE_OK) {
        if (st) sqlite3_finalize(st);
        return NULL;
    }
    return st;
}

static inline void dsearch_sql_bind_text(sqlite3_stmt* st, int idx, const char* s, int len) {
    if (!st) return;
    sqlite3_bind_text(st, idx, s ? s : "", len, SQLITE_STATIC);
}

static inline void dsearch_sql_bind_int64(sqlite3_stmt* st, int idx, int64_t v) {
    if (!st) return;
    sqlite3_bind_int64(st, idx, v);
}

static inline int dsearch_sql_step_row(sqlite3_stmt* st) {
    return (st && sqlite3_step(st) == SQLITE_ROW) ? 1 : 0;
}

static inline const char* dsearch_sql_col_text(sqlite3_stmt* st, int col) {
    const unsigned char* p = sqlite3_column_text(st, col);
    return p ? (const char*)p : "";
}

static inline int dsearch_sql_col_bytes(sqlite3_stmt* st, int col) {
    return sqlite3_column_bytes(st, col);
}

static inline int64_t dsearch_sql_col_int64(sqlite3_stmt* st, int col) {
    return sqlite3_column_int64(st, col);
}

static inline int dsearch_sql_col_int(sqlite3_stmt* st, int col) {
    return sqlite3_column_int(st, col);
}

static inline void dsearch_sql_finalize(sqlite3_stmt* st) {
    if (st) sqlite3_finalize(st);
}

static inline int dsearch_sql_count_query(sqlite3* db, const char* sql, const char* param1) {
    sqlite3_stmt* st = dsearch_sql_prepare(db, sql);
    if (!st) return 0;
    if (param1) {
        sqlite3_bind_text(st, 1, param1, -1, SQLITE_STATIC);
    }
    int v = (sqlite3_step(st) == SQLITE_ROW) ? sqlite3_column_int(st, 0) : 0;
    sqlite3_finalize(st);
    return v;
}

static inline void dsearch_sql_pending_counts(
    const char* db_path,
    const char* text_model_id,
    int* out_pdf,
    int* out_img,
    int* out_text_emb,
    int* out_img_emb
) {
    *out_pdf = 0;
    *out_img = 0;
    *out_text_emb = 0;
    *out_img_emb = 0;
    sqlite3* db = NULL;
    if (sqlite3_open_v2(db_path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return;
    }
    sqlite3_busy_timeout(db, 2000);
    *out_pdf = dsearch_sql_count_query(
        db,
        "SELECT COUNT(*) FROM model_jobs WHERE task = 'pdf_pages' AND status IN ('queued', 'processing') AND attempts < 3",
        NULL);
    *out_img = dsearch_sql_count_query(
        db,
        "SELECT COUNT(*) FROM model_jobs WHERE task = 'image_ocr' AND status IN ('queued', 'processing') AND attempts < 3",
        NULL);
    *out_text_emb = dsearch_sql_count_query(
        db,
        "SELECT COUNT(*) FROM files f LEFT JOIN (SELECT DISTINCT path FROM embedding_vectors WHERE model_id = ?1 AND modality = 'text') ev ON ev.path = f.path WHERE f.has_body = 1 AND f.entry_kind != 'image' AND ev.path IS NULL",
        text_model_id);
    *out_img_emb = dsearch_sql_count_query(
        db,
        "SELECT COUNT(*) FROM files f "
        "WHERE f.entry_kind = 'image' "
        "AND NOT EXISTS (SELECT 1 FROM model_jobs mj WHERE mj.path = f.path AND mj.task = 'image_ocr' AND (mj.status = 'failed' OR mj.attempts >= 3)) "
        "AND (NOT EXISTS (SELECT 1 FROM embedding_vectors ev WHERE ev.path = f.path AND ev.modality = 'clip') "
        "OR (f.has_body = 1 AND NOT EXISTS (SELECT 1 FROM embedding_vectors ev WHERE ev.path = f.path AND ev.model_id = ?1 AND ev.modality = 'text')))",
        text_model_id);
    sqlite3_close(db);
}

#endif
