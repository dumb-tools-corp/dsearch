# dsearch architecture

`dsearch` (v0.2.5) is a local-first indexing and hybrid retrieval engine implemented in **V** (`src/`) with a minimal **C++17 ONNX Runtime** FFI bridge (`cpp/`). It works independently of any desktop shell or browser. The CLI and background `inotify` daemon share one SQLite index, configuration file, and local ML pipeline.

## System overview

~~~text
                 Filesystem roots
                        |
             Scanner / inotify daemon
                        |
   Extraction: text, EPUB/Office ZIP, PDF, scrvn2write notes, OCR
                        |
                   SQLite index (v11)
        (FTS5 + trigram + sparse TF-IDF + vectors)
                        |
        +---------------+---------------+
        |                               |
  dsearch search                  dsearch query
  (human CLI)              (JSON output for launchers)
~~~

## Module layout

- **CLI (`src/main.v`, `src/cli/`):** parses commands (`search`/`find`, `query`, `index`, `daemon`, `ocr`, `status`, `doctor`, `config`), renders highlighted human output or structured JSON for launchers, and manages validated config updates.
- **Configuration (`src/config/`):** loads and writes `~/.config/dsearch/config.toml`, applies environment overrides, clamps numeric limits to safe ranges, and checks required external tools.
- **Domain (`src/domain/`):** math-aware tokenization with symbol aliases and stopword filtering, sparse TF-IDF weighting (`MAX_DOC_TERMS = 4000`), BM25 + zero-allocation hybrid ranker, inline query filters (`type:`, `filetype:`, `ext:`, `source:`, `in:`, `after:`), and Markdown OCR layout reconstruction.
- **Filesystem & extractors (`src/fs/`):**
  - Nanosecond-precision `mtime` directory scanner (`stat_ns.h`) and Linux `inotify` recursive watcher.
  - Streaming BLAKE3 content hashing.
  - Pure-V ZIP/Deflate + XML/XHTML extractor for Office & eBook formats with streaming local-file-header recovery for truncated archives.
  - Poppler PDF page extractor, `scrvn2write` handwritten/canvas notebook extractor, and binary PNG/GIF/WEBP/JPEG header parser.
- **ML bridge (`src/ml/`, `cpp/`):** minimal `extern "C"` C++17 wrapper over ONNX Runtime (`cpp/ml_ffi.cpp`, `cpp/ort_min_api.h`) using `stb_image.h` for image decoding. Runs WordPiece MiniLM text embeddings, BPE/vision CLIP ViT-B/32 embeddings, and PP-OCR printed/handwriting detection and recognition. Packaged into `cpp/libdsearch_ml.a` (a thin archive combining `cpp/ml_ffi.o` and static `libonnxruntime.a` when present, or falling back to `dlopen("libonnxruntime.so")`) and linked automatically via V `#flag` directives in `src/ml/ml.v`.
- **SQLite storage (`src/store/`):** WAL-mode SQLite v11 database with `files`, `inode_map`, `files_fts`, `pdf_pages`, `pdf_pages_fts`, `pdf_pages_trigram`, pure-SQL TF-IDF tables (`doc_terms`, `term_postings`, `idf_stats`, `doc_meta`), chunked `embedding_vectors`, `image_cache`, `content_hashes`, `model_jobs`, and `worker_metrics`.
- **Application services (`src/app/`):** incremental sync and phased image sync (`sync.v`), `inotify` daemon loop (`watcher.v`), query & RRF fusion (`query.v`), CPU/battery/nice/ionice resource governor (`resources.v`), and Hyprland/Wayland `cliphist`/`wl-copy` OCR workflow (`ocr.v`).

## Local-first data flow

All indexing, OCR, thumbnail extraction, and embedding inference run locally with no network access during operation. `dsearch` stores its SQLite index (`content-index.db`), daemon state, and preview cache under `paths.state_dir` (default `~/.local/state/dsearch`) and model weights under `paths.models_dir` (default `~/.local/share/dsearch/models`).

## Modalities & document formats

- **Plain text & code:** direct UTF-8 read with line-level match location.
- **Office & eBooks (`.epub`, `.docx`, `.pptx`, `.xlsx`, `.odt`, `.ods`, `.odp`, `.odg`, `.odf`):** pure-V ZIP/Deflate + structured XML/XHTML extraction with streaming local-file-header fallback for truncated archives, intra-word run preservation, EPUB cover extraction, and Office embedded thumbnail caching.
- **Handwritten & canvas notes (`.scrvn`, `.xopp`, `.rnote`, `.svgz`):** uses `scrvn2write` to inspect pages, extract native text, temporarily render high-contrast `--ocr` PNGs for PP-OCR handwriting recognition (cleaned up immediately after OCR), store per-page text/trigrams and dense vectors, and serve embedded `.scrvn` root thumbnails or rendered page previews.
- **PDFs:** one-pass Poppler text extraction; scanned/image-only pages are rendered on demand for OCR.
- **Images:** PP-OCR printed text extraction and CLIP ViT-B/32 visual embeddings.
- **Text vectors:** quantized `all-MiniLM-L6-v2` chunked embeddings (`1200`-char chunks with `150`-char overlap) for documents, notes, and OCR'd content.

## Index integrity & dependency guard

- Startup dependency verification ensures required external tools (`scrvn2write` when `indexing.notes.enabled = true`, Poppler `pdfinfo`/`pdftotext`/`pdftoppm` when `indexing.pdf.enabled = true`) are installed before running indexing or daemon commands.
- SQLite schema migrations (`PRAGMA user_version = 11`) preserve existing indexes while upgrading `embedding_vectors` to chunked multi-vector rows, re-queuing truncated PDFs when page limits expand, and dropping legacy `web_*` and `conversations`/`messages` tables from pre-v0.2.2 releases.
- Deletes remove related page, embedding, FTS, content hash, and cache rows transactionally.
