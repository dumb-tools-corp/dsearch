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

DsearchMlCtx* dsearch_ml_new(const char* models_dir, const char* ocr_printed_dir,
                             const char* ocr_handwriting_dir, int threads);
void dsearch_ml_free(DsearchMlCtx* ctx);

int dsearch_ml_embed_text(DsearchMlCtx* ctx, const char* text, float* out_vec, int max_dims,
                          char* err_buf, int err_cap);
int dsearch_ml_embed_text_batch(DsearchMlCtx* ctx, const char** texts, int count, float* out_vecs,
                                int max_dims, char* err_buf, int err_cap);
int dsearch_ml_embed_clip_text(DsearchMlCtx* ctx, const char* text, float* out_vec, int max_dims,
                               char* err_buf, int err_cap);
int dsearch_ml_embed_clip_image(DsearchMlCtx* ctx, const char* image_path, float* out_vec, int max_dims,
                                char* err_buf, int err_cap);

DsearchOcrResultC dsearch_ml_ocr_boxes(DsearchMlCtx* ctx, const char* image_path, int handwriting);
void dsearch_ml_free_ocr_result(DsearchOcrResultC* res);
int dsearch_ml_caption_image(DsearchMlCtx* ctx, const char* image_path, char* out_buf, int out_cap,
                             char* err_buf, int err_cap);

int dsearch_ml_force_unload_all(DsearchMlCtx* ctx);
int dsearch_ml_force_unload_embeddings(DsearchMlCtx* ctx);
int dsearch_ml_force_unload_ocr(DsearchMlCtx* ctx);

#ifdef __cplusplus
}
#endif
