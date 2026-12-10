# Indexing reliability and hybrid retrieval

`dsearch` provides a complete local retrieval path for lexical, document-semantic, and cross-modal visual search. All model inference runs in-process through the V + C++17 ONNX Runtime bridge; no Python worker or PyTorch runtime is required.

## Implemented safeguards

- **Nanosecond `mtime` + BLAKE3 change detection:** the scanner records nanosecond modification timestamps (`src/fs/stat_ns.h`) and loads stored BLAKE3 digests from SQLite in one read. Files whose bytes changed despite an unchanged size/mtime are reindexed.
- **Transactional PDF & note page updates:** `pdf_pages` rows are replaced transactionally only after successful extraction. Failed Poppler or OCR passes preserve the last known-good index and remain retryable.
- **On-demand previews & scanned-page OCR:** PDF previews are rendered on demand for visible search results (`query` mode). Scanned pages are rendered during indexing only when OCR needs their pixels.
- **Bounded PDF extraction:** PDF extraction enforces `indexing.pdf.page_limit` (default `2000`, clamped `1..5000`) directly in Poppler.
- **Retryable OCR & model jobs:** PDF and image OCR jobs in `model_jobs` are atomically claimed, attempt counts are recorded, stale `processing` jobs are recovered automatically, and failures are retried.
- **Empty OCR vs inference failure:** image OCR distinguishes a valid empty recognition from an inference error. Failed OCR preserves previous OCR text and stays queued for retry.
- **Resilient ZIP/XML document extraction:** pure-V extraction for `epub`, `docx`, `pptx`, `xlsx`, and ODF (`odt`/`ods`/`odp`/`odg`/`odf`) enforces per-member and aggregate decompressed-byte limits, supports streaming local-file-header fallback for truncated ZIP/EPUB archives, preserves intra-word XML runs, and caches covers/embedded thumbnails.
- **Handwritten & canvas notes:** `.scrvn`, `.xopp`, `.rnote`, and `.svgz` files integrate with `scrvn2write` to extract native text, render temporary high-contrast `--ocr` PNGs for PP-OCR handwriting recognition (removed immediately after OCR), store per-page FTS5 + `trigram` indexes and chunked dense vectors, and serve embedded `.scrvn` thumbnails or rendered page previews.
- **Pure-SQL TF-IDF rebuild:** sparse `idf_stats` and `term_postings` tables are rebuilt directly inside SQLite from `doc_terms` (capped at `MAX_DOC_TERMS = 4000` per document) without loading the entire corpus into process memory.
- **Startup dependency preflight:** verifies `scrvn2write` (when `indexing.notes.enabled = true`) and Poppler tools (`pdfinfo`, `pdftotext`, `pdftoppm` when `indexing.pdf.enabled = true`) before running indexing or daemon commands.
- **Math-aware tokenization:** retains math variables/symbols via symbol aliases while discarding ordinary prose stopwords.
- **Hybrid semantic retrieval & RRF:** optional chunked quantized `all-MiniLM-L6-v2` document vectors (`1200`-char chunks, `150`-char overlap, up to `4096` chunks/doc) and shared `CLIP ViT-B/32` text/image vectors fuse with lexical/FTS5/BM25 results via reciprocal-rank fusion.
- **Diagnostics:** `dsearch doctor` reports config roots, external tool availability, `inotify` watch limits, model files, SQLite `PRAGMA quick_check` integrity, file counts, and embedding coverage; `dsearch status` reports daemon heartbeat, pause reason, queues, and resource ceilings.

## Resource controls

- **CPU-only inference:** thread counts are configured by `models.inference_threads` and capped by `resources.max_inference_threads` (default `2`, max `8`).
- **Low-priority background execution:** the daemon and image sync run at configurable `nice` (default `19`) and `ionice` idle class (`resources.ionice_idle = true`), and pause heavy background work on battery (`resources.pause_on_battery = true`) or when per-core CPU load exceeds `resources.max_cpu_load_per_core` (default `0.85`).
- **Bounded memory footprint:**
  - ONNX Runtime sessions disable the CPU memory arena (`DisableCpuMemArena`) to prevent unbounded allocator hoarding.
  - Loaded ONNX sessions are automatically unloaded after `resources.model_idle_timeout_seconds` (default `300`s) and explicitly unloaded between phased image-sync passes, followed by `malloc_trim`.
  - The generated `systemd` user unit (`make service`) additionally applies `MALLOC_ARENA_MAX=2`, `CPUQuota=50%`, `MemoryHigh=1280M`, `MemoryMax=1536M`, and `MemorySwapMax=256M`.
- **Batched image sync:** processes images in configurable batches (`indexing.images.batch_size`, default `2`, max `4`) and logs latency/RSS to `worker_metrics`.

## Deliberate boundaries

- Embeddings are opt-in (`indexing.embeddings_enabled = false` by default). Backfill existing indexes once with `dsearch index embed`; enabling the setting keeps vectors updated automatically during subsequent syncs and daemon activity.
- Separate VLM image captioning is intentionally omitted to keep memory usage bounded; PP-OCR text plus CLIP ViT-B/32 vectors serve as the visual retrieval signals.
