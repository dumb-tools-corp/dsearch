# dsearch architecture

`dsearch` (v0.2.1) is a local-first indexing and hybrid retrieval engine implemented in Rust. It works independently of any desktop shell or browser. The CLI, background `inotify` daemon, and headless loopback HTTP API share one SQLite index, configuration file, and local ML pipeline.

## System overview

~~~text
                 Filesystem roots
                        |
             Scanner / inotify daemon
                        |
   Extraction: text, EPUB/Office ZIP, PDF, scrvn2write notes, OCR
                        |
                  SQLite index
           (FTS5 + sparse TF-IDF + vectors)
                        |
        +---------------+---------------+
        |                               |
    CLI search                  Headless HTTP API
  (query / search)         (launchers & external clients)
~~~

## Main components

- **CLI:** configures roots and extractors, syncs the index, runs hybrid search and OCR, queries calendars, and reports diagnostics.
- **Indexing pipeline:** scans configured filesystem roots, computes BLAKE3 content hashes, extracts plain text, resilient ZIP/XML Office & eBook text, Poppler PDF pages, and `scrvn2write` handwritten/canvas notebook pages.
- **Multimodal pipeline:** runs PP-OCR printed-text recognition, Texo formula recognition (LaTeX), optional image captioning, and optional MiniLM/CLIP vector embeddings.
- **SQLite storage:** stores indexed files, per-page PDF and handwritten-note text/previews, FTS5 tables, sparse TF-IDF postings, dense embeddings, saved knowledge tables (for external plain-text/knowledge feeders), and background job state.
- **Hybrid retrieval:** combines filename/path matching, SQLite FTS5/BM25, sparse TF-IDF/math tokens, and optional MiniLM/CLIP dense vectors via reciprocal-rank fusion (RRF).
- **Headless HTTP API (`dsearch serve`):** exposes loopback-only search, compact launcher projection, preview lookup, status, settings, and calendar endpoints secured by a local bearer token.

## Local-first data flow

All indexing, OCR, thumbnail extraction, and embedding inference run locally. `dsearch` stores its SQLite index and preview cache under `paths.state_dir` (default `~/.local/state/dsearch`) and model weights under `paths.models_dir` (default `~/.local/share/dsearch/models`).

The HTTP service binds to loopback (`127.0.0.1:17891`) by default and requires bearer authentication on all non-health routes.

## Modalities & document formats

- **Plain text & code:** direct UTF-8 read with line-level match location.
- **Office & eBooks (`.epub`, `.docx`, `.pptx`, `.xlsx`, `.odt`, `.ods`, `.odp`, `.odg`, `.odf`):** pure-Rust `zip` + `quick-xml` extraction with streaming local-file-header recovery for truncated archives, intra-word run preservation, EPUB cover extraction, and Office embedded thumbnail caching.
- **Handwritten & canvas notes (`.scrvn`, `.xopp`, `.rnote`, `.svgz`):** uses `scrvn2write` to inspect pages, extract native text, temporarily render high-contrast `--ocr` PNGs for OCR (cleaned up immediately after OCR), store per-page text and dense vectors, and serve embedded `.scrvn` root thumbnails (or rendered page thumbnails).
- **PDFs:** one-pass Poppler text extraction; image-only pages are rendered on demand for OCR.
- **Images:** PP-OCR text, Texo math LaTeX, optional captions, and CLIP ViT-B/32 visual vectors.
- **Text vectors:** quantized all-MiniLM-L6-v2 embeddings for documents, notes, and OCR'd content.

## Index integrity & dependency guard

- Startup dependency verification ensures required external tools (`scrvn2write` when `indexing.notes.enabled = true`, Poppler utilities when `indexing.pdf.enabled = true`) are installed before running indexing/search/daemon commands.
- Additive SQLite schema migrations preserve existing indexes while cleanly triggering re-extraction when new format extractors are introduced (v7 → v8).
- Deletes remove related page, embedding, FTS, and cache rows transactionally.
