# dsearch configuration

`dsearch` uses one validated TOML configuration for its CLI, daemon, and launcher integrations.

The default file is `~/.config/dsearch/config.toml`. Override the location with `DSEARCH_CONFIG`, or set `XDG_CONFIG_HOME` to change the parent configuration directory. If the file does not exist, `dsearch` uses built-in defaults and does not write a configuration file automatically.

Create a starter file and inspect effective settings:

~~~sh
dsearch config init
dsearch config show
dsearch config path
~~~

## Example (built-in defaults)

~~~toml
[paths]
roots = [
    "~/Documents",
    "~/Downloads",
    "~/Pictures",
    "~/Videos",
    "~/Projects",
]

[search]
default_limit = 20
include_hidden = false
scan_max_depth = 6
scan_max_results = 5000
excluded_directories = [
    ".git",
    "node_modules",
    "__pycache__",
    ".venv",
    "venv",
    "target",
    "build",
    ".cache",
    "dist",
    ".next",
    ".cargo",
]
excluded_extensions = ["tmp", "part", "swp", "lock"]

[indexing]
embeddings_enabled = false

[indexing.pdf]
enabled = true
ocr_scanned_pages = true
page_limit = 2000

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
min_file_bytes = 10240
max_file_bytes = 26214400
min_dimension = 128
batch_size = 2
excluded_directories = [
    "assets",
    "asset",
    "cursors",
    "cursor",
    "icons",
    "icon",
    "themes",
    "theme",
    "sprites",
    "thumbnails",
    ".thumbnails",
]

[models]
inference_threads = 2
ocr_printed = "ppocr"
ocr_handwriting = "ppocr-handwriting"
ocr_formula = "texo-distill-f16.gguf"

[resources]
max_inference_threads = 2
model_idle_timeout_seconds = 300
max_workers = 1
nice_level = 19
ionice_idle = true
pause_on_battery = true
max_cpu_load_per_core = 0.85

[watch]
debounce_ms = 350
reconcile_interval_seconds = 60
poll_interval_ms = 150
~~~

Paths support normal TOML strings. Use absolute paths or `~`-prefixed paths; `dsearch` expands a leading `~` in configured search roots, state/model directories, and `indexing.notes.binary`.

## Configuration groups

- `paths.roots`: directories scanned by one-shot sync and watched by the daemon.
- `paths.state_dir` and `paths.models_dir`: index/cache directory (default `~/.local/state/dsearch`, or `$XDG_STATE_HOME/dsearch`) and model storage (default `~/.local/share/dsearch/models`, or `$XDG_DATA_HOME/dsearch/models`).
- `search.*`: result count (`1..100`), hidden files, scan depth (`1..32`), scan cap (`1..100000`), and excluded directory names/extensions.
- `indexing.embeddings_enabled`: whether semantic text (MiniLM) and visual (CLIP) embeddings are maintained and enabled by default in search.
- `indexing.pdf.*`: PDF page indexing, scanned-page OCR, and page limits (`1..5000`, default `2000`; requires Poppler `pdfinfo`/`pdftotext`/`pdftoppm`).
- `indexing.notes.*`: handwritten/canvas notebook indexing and OCR (`.scrvn`, `.xopp`, `.rnote`, `.svgz`, page limit `1..2000`) via `scrvn2write` (must be installed when `enabled = true`).
- `indexing.documents.*`: ZIP/XML document text & thumbnail extraction toggles for `epub`, `docx`, `pptx`, `xlsx`, and `odf` (`.odt`/`.ods`/`.odp`/`.odg`/`.odf`).
- `indexing.images.*`: standalone image indexing, printed OCR, size/dimension thresholds, batch size (`1..4`), and skipped directories.
- `models.*`: ONNX Runtime thread count (clamped to `resources.max_inference_threads`) and OCR model subdirectories/paths relative to `paths.models_dir`.
- `resources.*`: CPU inference thread ceiling (`1..8`), idle model unload timeout in seconds (`0..86400`, default `300`), max concurrent workers (`1..8`), process `nice` (`0..19`), `ionice` idle class, battery pausing (`pause_on_battery`), and per-core load average pause threshold (`0.0..10.0`).
- `watch.*`: filesystem event debounce (`50..5000` ms), reconciliation interval (`5..3600` s), and poll interval (`25..2000` ms).

`dsearch` does not extract arbitrary embedded image objects from otherwise text-based PDFs. `indexing.pdf.ocr_scanned_pages` controls OCR of scanned/image-only PDF pages.

## Updating settings

Edit `config.toml` directly (required for list settings such as `paths.roots` or `excluded_directories`), or use `dsearch config set` for supported scalar options:

~~~sh
dsearch config set search.default_limit 25
dsearch config set search.include_hidden false
dsearch config set indexing.embeddings_enabled true
dsearch config set indexing.pdf.enabled true
dsearch config set indexing.pdf.ocr_scanned_pages true
dsearch config set indexing.pdf.page_limit 2000
dsearch config set indexing.notes.enabled true
dsearch config set indexing.notes.ocr_pages true
dsearch config set indexing.notes.binary scrvn2write
dsearch config set indexing.images.enabled true
dsearch config set indexing.images.ocr true
dsearch config set models.inference_threads 2
dsearch config set resources.pause_on_battery true
dsearch config set resources.max_cpu_load_per_core 0.85
dsearch config set resources.model_idle_timeout_seconds 300
~~~

`config set` validates the key and writes the updated `config.toml`, refusing unknown keys. `config show` prints effective settings after validation, clamping, and environment overrides.

## Environment overrides

TOML is the primary source of truth, with environment overrides supported for service-level configuration and testing:

- `DSEARCH_CONFIG` (or `XDG_CONFIG_HOME`)
- `DSEARCH_STATE_DIR` (or `XDG_STATE_HOME`)
- `DSEARCH_MODELS_DIR` (or `XDG_DATA_HOME`)
- `DSEARCH_EMBEDDINGS` (`1`/`true` to enable)
- `DSEARCH_INFERENCE_THREADS`
- `DSEARCH_IMAGE_BATCH_SIZE`
- `DSEARCH_PDF_PAGE_LIMIT`
- `DSEARCH_PAUSE_ON_BATTERY` (`1`/`true` to enable)

## Client and launcher integration

External shells and launchers should delegate indexing and querying to `dsearch` rather than duplicating configuration:

- `dsearch query "<query>" [--limit N] [--semantic] [--image PATH]` (JSON output with preview paths)
- `dsearch status --json`
- `dsearch index sync` / `dsearch index sync-images` / `dsearch index embed`
- `dsearch config show` / `dsearch config set <key> <value>`

## Fixed implementation boundaries

Supported file-format lists, SQLite schema details, parser/decompression safety ceilings, and low-level OCR invariants remain code-owned to protect correctness and memory use. Configurable limits are validated and clamped to safe ranges on load.
