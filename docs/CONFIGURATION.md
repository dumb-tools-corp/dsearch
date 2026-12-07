# dsearch configuration

dsearch uses one validated TOML configuration for its CLI, daemon, headless local HTTP service, and launcher integrations.

The default file is `~/.config/dsearch/config.toml`. Override the location with `DSEARCH_CONFIG`, or set `XDG_CONFIG_HOME` to change the parent configuration directory. If the file does not exist, dsearch uses built-in defaults. It does not write a configuration file automatically.

Create a starter file and inspect effective settings:

~~~sh
dsearch config init
dsearch config show
dsearch config path
~~~

## Example

~~~toml
[paths]
roots = ["~/Documents", "~/Downloads", "~/Pictures", "~/Videos", "~/Projects"]

[search]
default_limit = 25
include_hidden = false
scan_max_depth = 6
scan_max_results = 5000
excluded_directories = [".git", "node_modules", ".cache", "target", "build"]
excluded_extensions = ["tmp", "part", "swp", "lock"]

[indexing]
embeddings_enabled = false

[indexing.pdf]
enabled = true
ocr_scanned_pages = true
page_limit = 500

[indexing.notes]
enabled = true
ocr_pages = true
page_limit = 200
binary = "scrvn2write"
extensions = ["scrvn", "xopp", "rnote", "svgz"]

[indexing.documents]
enabled = true
epub = true
docx = true
pptx = true
xlsx = true
odf = true

[indexing.images]
enabled = true
ocr = true
captions = false
min_file_bytes = 10240
max_file_bytes = 26214400
min_dimension = 128
batch_size = 2
excluded_directories = ["assets", "icons", "themes", "thumbnails"]

[models]
inference_threads = 2
ocr_printed = "ppocr"
ocr_formula = "texo-distill-f16.gguf"

[resources]
max_inference_threads = 2

[watch]
debounce_ms = 350
reconcile_interval_seconds = 60
poll_interval_ms = 150
~~~

Paths support normal TOML strings. Use absolute paths or paths relative to the home directory; dsearch expands a leading `~` in configured search roots, state directories and model directories.

## Configuration groups

- `paths.roots`: directories scanned by one-shot sync and the daemon.
- `paths.state_dir` and `paths.models_dir`: index/cache (default `~/.local/state/dsearch`, or `$XDG_STATE_HOME/dsearch`) and model storage (default `~/.local/share/dsearch/models`, or `$XDG_DATA_HOME/dsearch/models`).
- `search.*`: result count, hidden files, scan depth, scan cap and excluded directory names/extensions.
- `indexing.pdf.*`: PDF page indexing, scanned-page OCR and page limits (requires Poppler `pdfinfo`/`pdftotext`/`pdftoppm`).
- `indexing.notes.*`: handwritten/canvas notebook indexing and OCR (`.scrvn`, `.xopp`, `.rnote`, `.svgz`) via `scrvn2write` (must be installed when `enabled = true`).
- `indexing.documents.*`: ZIP/XML document text & thumbnail extraction toggles for `epub`, `docx`, `pptx`, `xlsx`, and `odf` (`.odt`/`.ods`/`.odp`/`.odg`/`.odf`).
- `indexing.images.*`: standalone image indexing, printed OCR, optional captioning, size/dimension thresholds, batch size and skipped directories.
- `indexing.embeddings_enabled`: whether semantic text and visual embeddings are maintained and used by default search.
- `models.*` and `resources.*`: OCR model paths and CPU inference budget.
- `watch.*`: filesystem event debounce, reconciliation and polling intervals.
- `frontend.*`: local loopback HTTP API bind address (`127.0.0.1:17891`).
- `web.*` and `conversations.*`: storage settings for external plain-text/knowledge ingestion tools.
- `calendar.*`: calendar globs and default event duration.

dsearch does not claim to extract every arbitrary embedded image object from otherwise text-based PDFs. The PDF image setting controls OCR of scanned/image-only pages. Embedded-object extraction would be a separate feature.

## Updating settings

Edit TOML directly, or use the validated setter for common options:

~~~sh
dsearch config set indexing.pdf.ocr_scanned_pages true
dsearch config set indexing.notes.enabled true
dsearch config set indexing.images.enabled true
dsearch config set indexing.embeddings_enabled true
dsearch config set paths.roots '["/home/me/Documents", "/home/me/Notes"]'
~~~

For list settings, pass a JSON array or a comma-separated list. `config set` writes the configuration file and refuses unknown keys. `config show` displays effective settings after validation and environment overrides.

Legacy environment overrides remain supported for state/model directories, semantic indexing, inference threads, PDF page limits and image captions. TOML is the normal source of truth; environment variables are intended for service-level overrides and temporary testing.

## Client and launcher integration

All clients should use dsearch's own configuration rather than duplicating search limits or indexing environment variables. For example:

- `dsearch query QUESTION`
- `dsearch index sync`
- `dsearch index sync-images`

A desktop launcher may read `dsearch config show` to display effective settings and use `dsearch config set` to change supported values. This is not specific to Quickshell; any shell, launcher or application can follow the same contract.

## Fixed implementation boundaries

Supported file-format lists, SQLite schema details, parser/decompression safety ceilings and low-level OCR engine invariants remain code-owned. They protect correctness and memory use rather than express ordinary user policy. Configurable limits are validated and clamped to safe ranges.
