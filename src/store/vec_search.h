#ifndef DSEARCH_VEC_SEARCH_H
#define DSEARCH_VEC_SEARCH_H

#include <math.h>
#include <sqlite3.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef __AVX2__
#include <immintrin.h>
#endif

typedef struct DsearchVecHitC {
    char* path;
    int page_no;
    char* snippet;
    float sim;
    int64_t mtime;
    uint64_t size;
    int is_dir;
    char* entry_kind;
} DsearchVecHitC;

// Flat contiguous SQ8 cache (~5.6 MB for 14.5k 384-dim chunks -> 0.25 ms AVX2 scan!).
typedef struct DsearchVecCache {
    int64_t data_version;
    char model_id[64];
    char modality[16];
    int dims;
    int count;
    int8_t* vecs;       // count * dims contiguous int8_t
    float* inv_norms;   // count precomputed 1/||iv||
    int64_t* rowids;    // SQLite rowid for top-K metadata fetch
} DsearchVecCache;

typedef struct DsearchVecDb {
    sqlite3* db;
    sqlite3_stmt* meta_stmt;
    DsearchVecCache caches[2]; // Slot 0: text (MiniLM), Slot 1: clip — prevents cache thrashing on hybrid queries!
} DsearchVecDb;

static inline void* dsearch_aligned_alloc32(size_t bytes) {
    void* p = NULL;
    if (bytes == 0) bytes = 32;
    if (posix_memalign(&p, 32, bytes) != 0) return NULL;
    return p;
}

static inline void* dsearch_aligned_realloc32(void* old_ptr, size_t old_bytes, size_t new_bytes) {
    void* np = dsearch_aligned_alloc32(new_bytes);
    if (!np) return NULL;
    if (old_ptr && old_bytes > 0) {
        memcpy(np, old_ptr, old_bytes < new_bytes ? old_bytes : new_bytes);
        free(old_ptr);
    }
    return np;
}

static inline char* dsearch_vec_strdup(const char* s) {
    if (!s) s = "";
    size_t n = strlen(s) + 1;
    char* p = (char*)malloc(n);
    if (p) memcpy(p, s, n);
    return p;
}

static inline void dsearch_cache_clear(DsearchVecCache* c) {
    free(c->vecs);
    free(c->inv_norms);
    free(c->rowids);
    memset(c, 0, sizeof(*c));
}

static inline sqlite3* dsearch_vec_open(const char* path) {
    sqlite3* db = NULL;
    if (sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return NULL;
    }
    sqlite3_busy_timeout(db, 5000);
    sqlite3_exec(db, "PRAGMA cache_size=-4000;", NULL, NULL, NULL);
    DsearchVecDb* wrap = (DsearchVecDb*)calloc(1, sizeof(DsearchVecDb));
    wrap->db = db;
    return (sqlite3*)wrap;
}

static inline void dsearch_vec_close(sqlite3* handle) {
    if (!handle) return;
    DsearchVecDb* wrap = (DsearchVecDb*)handle;
    if (wrap->meta_stmt) sqlite3_finalize(wrap->meta_stmt);
    dsearch_cache_clear(&wrap->caches[0]);
    dsearch_cache_clear(&wrap->caches[1]);
    if (wrap->db) sqlite3_close(wrap->db);
    free(wrap);
}

static inline void dsearch_vec_free_hits(DsearchVecHitC* hits, int count) {
    for (int i = 0; i < count; ++i) {
        free(hits[i].path);
        free(hits[i].snippet);
        free(hits[i].entry_kind);
    }
}

static inline int64_t dsearch_db_data_version(sqlite3* db) {
    sqlite3_stmt* st = NULL;
    int64_t v = -1;
    if (sqlite3_prepare_v2(db, "PRAGMA data_version;", -1, &st, NULL) == SQLITE_OK) {
        if (sqlite3_step(st) == SQLITE_ROW) v = sqlite3_column_int64(st, 0);
        sqlite3_finalize(st);
    }
    return v;
}

static inline int64_t dsearch_sum_sq_i8(const int8_t* v, int n) {
    int i = 0;
    int64_t nsq = 0;
#ifdef __AVX2__
    __m256i acc = _mm256_setzero_si256();
    for (; i + 16 <= n; i += 16) {
        __m256i x = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i*)(v + i)));
        acc = _mm256_add_epi32(acc, _mm256_madd_epi16(x, x));
    }
    int32_t td[8];
    _mm256_storeu_si256((__m256i*)td, acc);
    nsq = (int64_t)td[0] + td[1] + td[2] + td[3] + td[4] + td[5] + td[6] + td[7];
#endif
    for (; i < n; ++i) nsq += (int32_t)v[i] * (int32_t)v[i];
    return nsq;
}

static inline DsearchVecCache* dsearch_ensure_cache(DsearchVecDb* w, const char* model_id, const char* modality, int q_len) {
    int64_t ver = dsearch_db_data_version(w->db);
    int slot = (modality && strcmp(modality, "clip") == 0) ? 1 : 0;
    DsearchVecCache* c = &w->caches[slot];
    if (c->vecs && c->data_version == ver && c->dims == q_len &&
        strcmp(c->model_id, model_id) == 0 && strcmp(c->modality, modality) == 0) {
        return c;
    }
    dsearch_cache_clear(c);
    c->data_version = ver;
    c->dims = q_len;
    snprintf(c->model_id, sizeof(c->model_id), "%s", model_id);
    snprintf(c->modality, sizeof(c->modality), "%s", modality);

    sqlite3_stmt* stmt = NULL;
    const char* sql = "SELECT rowid, dimensions, vector FROM embedding_vectors WHERE model_id = ?1 AND modality = ?2";
    if (sqlite3_prepare_v2(w->db, sql, -1, &stmt, NULL) != SQLITE_OK) return c;
    sqlite3_bind_text(stmt, 1, model_id, -1, SQLITE_STATIC);
    sqlite3_bind_text(stmt, 2, modality, -1, SQLITE_STATIC);

    int cap = 1024;
    c->vecs = (int8_t*)dsearch_aligned_alloc32((size_t)cap * (size_t)q_len);
    c->inv_norms = (float*)dsearch_aligned_alloc32((size_t)cap * sizeof(float));
    c->rowids = (int64_t*)malloc((size_t)cap * sizeof(int64_t));
    if (!c->vecs || !c->inv_norms || !c->rowids) {
        sqlite3_finalize(stmt);
        dsearch_cache_clear(c);
        return c;
    }

    while (sqlite3_step(stmt) == SQLITE_ROW) {
        if (sqlite3_column_int(stmt, 1) != q_len) continue;
        const uint8_t* blob = (const uint8_t*)sqlite3_column_blob(stmt, 2);
        int blen = sqlite3_column_bytes(stmt, 2);
        if (!blob) continue;

        if (c->count >= cap) {
            int old_cap = cap;
            cap *= 2;
            int8_t* nv = (int8_t*)dsearch_aligned_realloc32(c->vecs, (size_t)old_cap * (size_t)q_len, (size_t)cap * (size_t)q_len);
            float* nn = (float*)dsearch_aligned_realloc32(c->inv_norms, (size_t)old_cap * sizeof(float), (size_t)cap * sizeof(float));
            int64_t* nr = (int64_t*)realloc(c->rowids, (size_t)cap * sizeof(int64_t));
            if (!nv || !nn || !nr) {
                if (nv) c->vecs = nv;
                if (nn) c->inv_norms = nn;
                if (nr) c->rowids = nr;
                sqlite3_finalize(stmt);
                dsearch_cache_clear(c);
                return c;
            }
            c->vecs = nv;
            c->inv_norms = nn;
            c->rowids = nr;
        }
        int8_t* dst = c->vecs + (size_t)c->count * (size_t)q_len;
        int64_t nsq = 0;
        if (blen == 4 + q_len) {
            memcpy(dst, blob + 4, (size_t)q_len);
            nsq = dsearch_sum_sq_i8(dst, q_len);
        } else if (blen == q_len * 4) {
            const float* fv = (const float*)blob;
            float max_a = 0.0f;
            for (int i = 0; i < q_len; ++i) { float a = fabsf(fv[i]); if (a > max_a) max_a = a; }
            float inv = max_a > 1e-12f ? (127.0f / max_a) : 1.0f;
            for (int i = 0; i < q_len; ++i) {
                int q = (int)lrintf(fv[i] * inv);
                dst[i] = (int8_t)(q < -127 ? -127 : (q > 127 ? 127 : q));
            }
            nsq = dsearch_sum_sq_i8(dst, q_len);
        } else {
            continue;
        }
        if (nsq <= 0) continue;
        c->inv_norms[c->count] = 1.0f / sqrtf((float)nsq);
        c->rowids[c->count] = sqlite3_column_int64(stmt, 0);
        c->count++;
    }
    sqlite3_finalize(stmt);
    return c;
}

#ifdef __AVX2__
static inline int32_t dsearch_hsum_epi32(__m256i vsum) {
    __m128i lo = _mm256_castsi256_si128(vsum);
    __m128i hi = _mm256_extracti128_si256(vsum, 1);
    __m128i s4 = _mm_add_epi32(lo, hi);
    s4 = _mm_add_epi32(s4, _mm_shuffle_epi32(s4, _MM_SHUFFLE(1, 0, 3, 2)));
    s4 = _mm_add_epi32(s4, _mm_shuffle_epi32(s4, _MM_SHUFFLE(2, 3, 0, 1)));
    return _mm_cvtsi128_si32(s4);
}

// Quant-style 4-way simultaneous AVX2 GEMV kernel: loads q16 ONCE per 4 database vectors!
static inline void dsearch_dot4_i16_i8(const int16_t* q16,
                                       const int8_t* v0, const int8_t* v1,
                                       const int8_t* v2, const int8_t* v3,
                                       int n, float out4[4]) {
    int i = 0;
    __m256i d0 = _mm256_setzero_si256();
    __m256i d1 = _mm256_setzero_si256();
    __m256i d2 = _mm256_setzero_si256();
    __m256i d3 = _mm256_setzero_si256();
    for (; i + 16 <= n; i += 16) {
        __m256i vq = _mm256_load_si256((const __m256i*)(q16 + i));
        d0 = _mm256_add_epi32(d0, _mm256_madd_epi16(vq, _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i*)(v0 + i)))));
        d1 = _mm256_add_epi32(d1, _mm256_madd_epi16(vq, _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i*)(v1 + i)))));
        d2 = _mm256_add_epi32(d2, _mm256_madd_epi16(vq, _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i*)(v2 + i)))));
        d3 = _mm256_add_epi32(d3, _mm256_madd_epi16(vq, _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i*)(v3 + i)))));
    }
    int64_t r0 = dsearch_hsum_epi32(d0);
    int64_t r1 = dsearch_hsum_epi32(d1);
    int64_t r2 = dsearch_hsum_epi32(d2);
    int64_t r3 = dsearch_hsum_epi32(d3);
    for (; i < n; ++i) {
        int32_t qv = (int32_t)q16[i];
        r0 += qv * (int32_t)v0[i];
        r1 += qv * (int32_t)v1[i];
        r2 += qv * (int32_t)v2[i];
        r3 += qv * (int32_t)v3[i];
    }
    out4[0] = (float)r0;
    out4[1] = (float)r1;
    out4[2] = (float)r2;
    out4[3] = (float)r3;
}
#endif

// 32-wide dual-accumulator integer AVX2 dot-product (saturates both AVX2 multiply-add ports).
static inline float dsearch_dot_i16_i8(const int16_t* q16, const int8_t* iv, int n) {
    int i = 0;
    int64_t dot = 0;
#ifdef __AVX2__
    __m256i vdot0 = _mm256_setzero_si256();
    __m256i vdot1 = _mm256_setzero_si256();
    for (; i + 32 <= n; i += 32) {
        __m256i vi0 = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i*)(iv + i)));
        __m256i vq0 = _mm256_load_si256((const __m256i*)(q16 + i));
        __m256i vi1 = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i*)(iv + i + 16)));
        __m256i vq1 = _mm256_load_si256((const __m256i*)(q16 + i + 16));
        vdot0 = _mm256_add_epi32(vdot0, _mm256_madd_epi16(vq0, vi0));
        vdot1 = _mm256_add_epi32(vdot1, _mm256_madd_epi16(vq1, vi1));
    }
    for (; i + 16 <= n; i += 16) {
        __m256i vi = _mm256_cvtepi8_epi16(_mm_loadu_si128((const __m128i*)(iv + i)));
        __m256i vq = _mm256_load_si256((const __m256i*)(q16 + i));
        vdot0 = _mm256_add_epi32(vdot0, _mm256_madd_epi16(vq, vi));
    }
    dot = (int64_t)dsearch_hsum_epi32(_mm256_add_epi32(vdot0, vdot1));
#endif
    for (; i < n; ++i) dot += (int32_t)q16[i] * (int32_t)iv[i];
    return (float)dot;
}

static inline int dsearch_vec_search(sqlite3* handle, const float* q, int q_len,
                                     const char* model_id, const char* modality,
                                     float min_sim, int limit, DsearchVecHitC* out) {
    if (!handle || !q || q_len <= 0 || q_len > 1024 || limit <= 0 || !out) return 0;
    DsearchVecDb* w = (DsearchVecDb*)handle;
    float q_nsq = 0.0f;
    for (int i = 0; i < q_len; ++i) {
        if (!isfinite(q[i])) return 0;
        q_nsq += q[i] * q[i];
    }
    float q_norm = sqrtf(q_nsq);
    if (q_norm <= 1e-6f) return 0;

    DsearchVecCache* c = dsearch_ensure_cache(w, model_id, modality, q_len);
    if (!c || c->count == 0) return 0;

    int16_t q16[1024] __attribute__((aligned(32)));
    float q16_nsq = 0.0f;
    float q_scale = 32767.0f / q_norm;
    for (int i = 0; i < q_len; ++i) {
        int v = (int)lrintf(q[i] * q_scale);
        q16[i] = (int16_t)(v > 32767 ? 32767 : (v < -32767 ? -32767 : v));
        q16_nsq += (float)q16[i] * (float)q16[i];
    }
    float inv_q16_norm = 1.0f / sqrtf(q16_nsq);

    // Keep top (limit * 4) raw chunks in a tiny stack buffer (0.25 ms scan!), then deduplicate by path.
    int top_cap = limit * 4;
    if (top_cap > 256) top_cap = 256;
    int64_t top_rids[256];
    float top_sims[256];
    int top_n = 0, worst = 0;

    int idx = 0;
#ifdef __AVX2__
    const size_t stride = (size_t)q_len;
    for (; idx + 4 <= c->count; idx += 4) {
        if (idx + 8 < c->count) {
            __builtin_prefetch(c->vecs + (size_t)(idx + 8) * stride, 0, 1);
            __builtin_prefetch(c->vecs + (size_t)(idx + 10) * stride, 0, 1);
        }
        const int8_t* base = c->vecs + (size_t)idx * stride;
        float dots[4];
        dsearch_dot4_i16_i8(q16, base, base + stride, base + 2 * stride, base + 3 * stride, q_len, dots);
        for (int b = 0; b < 4; ++b) {
            float sim = dots[b] * c->inv_norms[idx + b] * inv_q16_norm;
            if (__builtin_expect(sim < min_sim, 1)) continue;
            if (top_n < top_cap) {
                top_rids[top_n] = c->rowids[idx + b];
                top_sims[top_n] = sim;
                if (top_n == 0 || sim < top_sims[worst]) worst = top_n;
                top_n++;
            } else if (sim > top_sims[worst]) {
                top_rids[worst] = c->rowids[idx + b];
                top_sims[worst] = sim;
                worst = 0;
                for (int k = 1; k < top_n; ++k) if (top_sims[k] < top_sims[worst]) worst = k;
            }
        }
    }
#endif
    for (; idx < c->count; ++idx) {
        float sim = dsearch_dot_i16_i8(q16, c->vecs + (size_t)idx * (size_t)q_len, q_len) *
                    c->inv_norms[idx] * inv_q16_norm;
        if (sim < min_sim) continue;
        if (top_n < top_cap) {
            top_rids[top_n] = c->rowids[idx];
            top_sims[top_n] = sim;
            if (top_n == 0 || sim < top_sims[worst]) worst = top_n;
            top_n++;
        } else if (sim > top_sims[worst]) {
            top_rids[worst] = c->rowids[idx];
            top_sims[worst] = sim;
            worst = 0;
            for (int k = 1; k < top_n; ++k) if (top_sims[k] < top_sims[worst]) worst = k;
        }
    }
    if (top_n == 0) return 0;

    // Sort top_n descending by sim.
    for (int i = 1; i < top_n; ++i) {
        int64_t kr = top_rids[i]; float ks = top_sims[i];
        int j = i - 1;
        while (j >= 0 && top_sims[j] < ks) { top_rids[j + 1] = top_rids[j]; top_sims[j + 1] = top_sims[j]; j--; }
        top_rids[j + 1] = kr; top_sims[j + 1] = ks;
    }

    // Reuse pre-prepared statement across queries (zero SQL parse/plan overhead per query!).
    if (!w->meta_stmt) {
        const char* meta_sql =
            "SELECT ev.path, COALESCE(ev.page_no, 0), "
            "COALESCE(NULLIF(ev.snippet, ''), NULLIF(ic.ocr_text, ''), NULLIF(ic.caption_text, ''), ''), "
            "f.mtime, f.size, f.is_dir, COALESCE(f.entry_kind, '') "
            "FROM embedding_vectors ev "
            "JOIN files f ON f.path = ev.path "
            "LEFT JOIN image_cache ic ON ic.path = ev.path "
            "WHERE ev.rowid = ?1";
        if (sqlite3_prepare_v2(w->db, meta_sql, -1, &w->meta_stmt, NULL) != SQLITE_OK) return 0;
    }
    sqlite3_stmt* st = w->meta_stmt;
    int count = 0;
    for (int i = 0; i < top_n && count < limit; ++i) {
        sqlite3_reset(st);
        sqlite3_bind_int64(st, 1, top_rids[i]);
        if (sqlite3_step(st) != SQLITE_ROW) continue;
        const char* p = (const char*)sqlite3_column_text(st, 0);
        if (!p) continue;
        int dup = 0;
        for (int k = 0; k < count; ++k) if (strcmp(out[k].path, p) == 0) { dup = 1; break; }
        if (dup) continue;
        out[count].path = dsearch_vec_strdup(p);
        out[count].page_no = sqlite3_column_int(st, 1);
        out[count].snippet = dsearch_vec_strdup((const char*)sqlite3_column_text(st, 2));
        out[count].sim = top_sims[i];
        out[count].mtime = sqlite3_column_int64(st, 3);
        int64_t sz = sqlite3_column_int64(st, 4);
        out[count].size = (uint64_t)(sz > 0 ? sz : 0);
        out[count].is_dir = sqlite3_column_int(st, 5);
        out[count].entry_kind = dsearch_vec_strdup((const char*)sqlite3_column_text(st, 6));
        count++;
    }
    sqlite3_reset(st);
    return count;
}

static inline int dsearch_vec_quantize_legacy(const char* db_path) {
    sqlite3* db = NULL;
    if (sqlite3_open_v2(db_path, &db, SQLITE_OPEN_READWRITE, NULL) != SQLITE_OK) {
        if (db) sqlite3_close(db);
        return -1;
    }
    sqlite3_busy_timeout(db, 15000);
    sqlite3_exec(db, "BEGIN IMMEDIATE;", NULL, NULL, NULL);
    sqlite3_stmt *sel = NULL, *upd = NULL;
    int converted = 0;
    if (sqlite3_prepare_v2(db, "SELECT rowid, dimensions, vector FROM embedding_vectors WHERE length(vector) = dimensions * 4",
                           -1, &sel, NULL) == SQLITE_OK &&
        sqlite3_prepare_v2(db, "UPDATE embedding_vectors SET vector = ?1 WHERE rowid = ?2",
                           -1, &upd, NULL) == SQLITE_OK) {
        uint8_t* qbuf = NULL;
        int qcap = 0;
        while (sqlite3_step(sel) == SQLITE_ROW) {
            sqlite3_int64 rid = sqlite3_column_int64(sel, 0);
            int dims = sqlite3_column_int(sel, 1);
            const float* fv = (const float*)sqlite3_column_blob(sel, 2);
            int blen = sqlite3_column_bytes(sel, 2);
            if (!fv || dims <= 0 || blen != dims * 4) continue;
            if (4 + dims > qcap) { qcap = 4 + dims; qbuf = (uint8_t*)realloc(qbuf, (size_t)qcap); }
            float max_abs = 0.0f;
            for (int i = 0; i < dims; ++i) { float a = fabsf(fv[i]); if (a > max_abs) max_abs = a; }
            float scale = max_abs > 1e-12f ? (max_abs / 127.0f) : 1.0f;
            float inv = 1.0f / scale;
            memcpy(qbuf, &scale, 4);
            int8_t* iv = (int8_t*)(qbuf + 4);
            for (int i = 0; i < dims; ++i) {
                int q = (int)lrintf(fv[i] * inv);
                iv[i] = (int8_t)(q < -127 ? -127 : (q > 127 ? 127 : q));
            }
            sqlite3_reset(upd);
            sqlite3_bind_blob(upd, 1, qbuf, 4 + dims, SQLITE_TRANSIENT);
            sqlite3_bind_int64(upd, 2, rid);
            if (sqlite3_step(upd) == SQLITE_DONE) converted++;
        }
        free(qbuf);
    }
    if (sel) sqlite3_finalize(sel);
    if (upd) sqlite3_finalize(upd);
    sqlite3_exec(db, "COMMIT;", NULL, NULL, NULL);
    sqlite3_close(db);
    return converted;
}

#endif
