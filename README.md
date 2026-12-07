# dsearch

`dsearch` (v0.2.1) is a local-first file, document, handwritten-note, and multimodal search engine written in Rust. It indexes local directories, extracts text and thumbnails from Office/eBook archives and handwritten notebooks, runs local OCR and optional dense vector embeddings, and exposes a fast CLI and headless loopback HTTP API.

`dsearch` is a standalone application with two entry points:
- **CLI** for indexing, hybrid lexical/semantic search, OCR, calendar queries, diagnostics, and configuration.
- **Headless local HTTP API** (`dsearch serve`) for desktop launchers (such as Quickshell) and external client tools.

## Capabilities

| Area | What it does |
| --- | --- |
| File indexing | Watches and synchronizes configured directories via Linux `inotify` with incremental updates and BLAKE3 content hashing |
| Document suite & eBooks | Resilient ZIP/XML extraction for `.epub` (including cover thumbnails and truncated-archive recovery), `.docx`, `.pptx`, `.xlsx`, and ODF (`.odt`, `.ods`, `.odp`, `.odg`, `.odf`) |
| Handwritten & canvas notes | Integrates with `scrvn2write` to extract text, temporarily render high-contrast pages for OCR, store vectors, and provide page/embedded thumbnails for `.scrvn`, `.xopp`, `.rnote`, and `.svgz` |
| PDF indexing | One-pass Poppler extraction, scanned-page OCR, per-page FTS5 search, and on-demand page thumbnails |
| Image understanding | Local Rust PP-OCR printed text extraction, Texo formula OCR (LaTeX), optional captions, and CLIP visual embeddings |
| Hybrid search | Combines filename matching, SQLite FTS5/BM25, sparse TF-IDF/math tokens, and optional MiniLM/CLIP dense vectors via reciprocal-rank fusion |
| Query filters | Supports inline filters: `type:notes`, `type:ebook`, `type:office`, `type:slides`, `type:pdf`, `type:image`, `type:code`, `in:calendar`, `after:YYYY-MM` |
| Headless HTTP API | Exposes loopback search, compact launcher projection, file previews, status, settings, and calendar endpoints |

## Quick start

### Requirements

- Rust toolchain and Cargo to build from source (Linux primary target).
- **Poppler** (`pdfinfo`, `pdftotext`, `pdftoppm`) when `indexing.pdf.enabled = true`.
- **[scrvn2write](https://github.com/oarabilekoore/scrvn2write)** (`make -C ~/Projects/scrvn2write install`) when `indexing.notes.enabled = true` (plus `bsdtar` for fast Zstd `.scrvn` root thumbnail extraction).
- `dsearch` verifies required enabled dependencies on startup and prints an actionable install/disable notice if any are missing (while keeping `dsearch doctor` and `dsearch config` accessible).
- OCR and semantic models are downloaded separately when their features are used.

### Build and install

~~~sh
cargo test
make install
~~~

The default install target is `~/.local/bin/dsearch`. Ensure that directory is on your `PATH`. Run `make service` to install and enable the user systemd unit.

### Configure indexed directories & file formats

~~~sh
dsearch config init
$EDITOR ~/.config/dsearch/config.toml
~~~

Configure roots under `[paths].roots`, handwritten notes under `[indexing.notes]`, and document formats under `[indexing.documents]`. Inspect effective settings with `dsearch config show`. See [Configuration](docs/CONFIGURATION.md).

### Index and search

~~~sh
dsearch index sync
dsearch query "type:notes double integral"
dsearch query "type:ebook Kelsier"
dsearch query "type:office Bernoulli"
dsearch search "heat exchanger"
dsearch doctor
~~~

Use `dsearch search` for broad cross-source search (files, calendar, and saved knowledge). Use `dsearch query` for document, handwritten-note, and multimodal retrieval (`--explain` shows lexical & vector score breakdowns).

### OCR and semantic search

~~~sh
make models
dsearch ocr file ./scan.png
dsearch ocr file ./equation.png --math
dsearch config set indexing.embeddings_enabled true
dsearch index embed
dsearch query "heat exchanger" --semantic
dsearch query --image ./diagram.png
~~~

First use downloads model files into `~/.local/share/dsearch/models`; inference runs fully offline afterward. See [Model setup](docs/MODELS.md).

## Common commands

| Command | Purpose |
| --- | --- |
| `dsearch index sync` | Synchronize configured file roots, documents, PDFs, and handwritten notes |
| `dsearch index embed` | Backfill MiniLM text and CLIP image vectors |
| `dsearch search QUERY` | Unified search across files, calendar, and saved knowledge |
| `dsearch query QUERY` | Hybrid lexical + semantic document and multimodal search |
| `dsearch query --image FILE` | Visual similarity search via CLIP |
| `dsearch ocr file FILE` | Extract printed text (or `--math` LaTeX) from an image |
| `dsearch daemon` | Run the Linux `inotify` watcher and incremental background indexer |
| `dsearch serve` | Run the headless loopback HTTP API (`127.0.0.1:17891`) |
| `dsearch status` | Show daemon health, queues, and resource pause state |
| `dsearch doctor` | Inspect dependencies, models, SQLite integrity, and runtime health |
| `dsearch config show` | Show effective configuration |

Use `dsearch --help` and `dsearch COMMAND --help` for the authoritative command and option list.

## Documentation

- [Architecture](docs/ARCHITECTURE.md)
- [Configuration](docs/CONFIGURATION.md)
- [Indexing reliability and hybrid retrieval](docs/INDEXING_RELIABILITY.md)
- [Local model setup](docs/MODELS.md)
- [Local API and knowledge storage](docs/PERSONAL_KNOWLEDGE.md)

## License

`dsearch` is distributed under AGPL-3.0-only. See [LICENSE](LICENSE). Model weights and third-party components retain their upstream licenses.
