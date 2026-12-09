#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct DsearchMlCtx DsearchMlCtx;

typedef struct DsearchOcrBoxC {
    double x0, y0, x1, y1, x2, y2, x3, y3;
    double score;
    char* text;
} DsearchOcrBoxC;

typedef struct DsearchOcrResultC {
    DsearchOcrBoxC* boxes;
    size_t count;
    char* error;
} DsearchOcrResultC;

DsearchMlCtx* dsearch_ml_new(const char* models_dir,
                             const char* ocr_printed_dir,
                             const char* ocr_handwriting_dir,
                             int threads,
                             uint64_t idle_timeout_secs);
void dsearch_ml_free(DsearchMlCtx* ctx);

// Embed a single text via MiniLM-L6-v2 (384-dim L2-normalized).
// Returns dimensions (>0) on success, <=0 on error (err_buf populated).
int dsearch_ml_embed_text(DsearchMlCtx* ctx, const char* text, float* out_vec, int max_dims,
                          char* err_buf, int err_cap);

// Embed a single CLIP text query (512-dim L2-normalized).
int dsearch_ml_embed_clip_text(DsearchMlCtx* ctx, const char* text, float* out_vec, int max_dims,
                               char* err_buf, int err_cap);

// Embed a single image file via CLIP ViT-B/32 vision (512-dim L2-normalized).
int dsearch_ml_embed_clip_image(DsearchMlCtx* ctx, const char* image_path, float* out_vec, int max_dims,
                                char* err_buf, int err_cap);

// Run PP-OCR (printed if handwriting==0, handwriting if handwriting!=0).
DsearchOcrResultC dsearch_ml_ocr_boxes(DsearchMlCtx* ctx, const char* image_path, int handwriting);
void dsearch_ml_free_ocr_result(DsearchOcrResultC* res);

// Unload idle or all loaded ONNX sessions; returns count of unloaded models.
int dsearch_ml_unload_idle(DsearchMlCtx* ctx);
int dsearch_ml_force_unload_all(DsearchMlCtx* ctx);
int dsearch_ml_force_unload_embeddings(DsearchMlCtx* ctx);
int dsearch_ml_force_unload_ocr(DsearchMlCtx* ctx);

#ifdef __cplusplus
}
#endif
