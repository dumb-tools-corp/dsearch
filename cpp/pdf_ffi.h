#pragma once
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

// Returns 1 if libpdfium is loaded and ready, 0 otherwise (caller falls back to Poppler).
int dsearch_pdf_available(void);

// Extracts up to max_pages pages (and up to max_chars characters total) of UTF-8 text joined by '\x0c'.
// Sets *out_page_count to total extracted pages. Caller must free with dsearch_pdf_free().
char* dsearch_pdf_extract_all_pages(const char* path, int max_pages, int max_chars, int* out_page_count);

// Renders 1-based page_no to a PNG file scaled so max(width, height) == max_dim. Returns 1 on success.
int dsearch_pdf_render_page_png(const char* path, int page_no, int max_dim, const char* out_png);

// Extracts up to max_images embedded images (>= min_dim x min_dim) from 1-based page_no as PNGs in out_dir.
// Returns number of images extracted, or -1 if PDFium is unavailable.
int dsearch_pdf_extract_page_images(const char* path, int page_no, const char* out_dir,
                                    int min_dim, int max_images);

void dsearch_pdf_free(void* p);

#ifdef __cplusplus
}
#endif
