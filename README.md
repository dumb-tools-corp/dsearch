# dsearch

Local-first file, document, handwritten-note, OCR, and multimodal semantic desktop search engine written in **V** with a minimal **C++17 ONNX Runtime** FFI bridge.

## Architecture
- **Pure V (`src/`):** CLI, TOML configuration (`~/.config/dsearch/config.toml`), tokenizer (math symbol aliases + 2-letter/English stopwords), TF-IDF (`MAX_DOC_TERMS = 4000`), BM25 + zero-allocation ranker, inline filters (`type:`, `filetype:`, `ext:`, `source:`, `in:`, `after:`), resilient ZIP/Deflate + structured XML/XHTML extractor (`epub`, `docx`, `pptx`, `xlsx`, `odt`/`ods`/`odp`/`odg`/`odf`), Poppler & `scrvn2write` extractors, binary PNG/GIF/WEBP/JPEG header parser, SQLite v11 repository & FTS5 (`files_fts`, `pdf_pages_fts`, `pdf_pages_trigram`), Linux `inotify` daemon, resource governor, and Hyprland/Wayland OCR clipboard workflow.
- **C++17 FFI (`cpp/`):** Minimal `extern "C"` bridge strictly for ONNX Runtime inference (`AllMiniLML6V2Q` WordPiece embeddings, `CLIP ViT-B/32` BPE text & vision embeddings via `stb_image.h`, and `PP-OCR` det/rec printed & handwriting OCR with idle session unloading and disabled CPU memory arenas).

## Build, Run & Install

### With `make`
```sh
make             # check, test, and development build
make build       # build cpp/libdsearch_ml.a and ./dsearch
make release     # optimised production build
make test        # run V unit & integration tests
make models      # install PP-OCR models
make install     # install release binary to ~/.local/bin/dsearch
make service     # install binary and enable/restart dsearch-daemon.service
```

### Plain `v` commands
`src/ml/ml.v` embeds the linker `#flag` directives for `cpp/libdsearch_ml.a` (and `src/store/` uses V's built-in `db.sqlite` and ORM), so once the C++ bridge archive exists (`make cpp/libdsearch_ml.a`, only needed after a fresh clone, `make clean`, or edits under `cpp/`), you can run, build, and test directly with `v`:

```sh
# From the repository root
v run src --help
v -o dsearch src
v test src

# Or from inside src/
v run . --help
v run main.v --help
v .
v test .
```

Pass `-cc gcc` (or set `export VFLAGS="-cc gcc"`) to skip V's initial `tcc` fallback warning when linking the C++ static archive.

## Quick Usage
```sh
dsearch --version
dsearch search "type:pdf thermodynamics" --semantic --explain
dsearch query "type:image diagram" --limit 5
dsearch index sync
dsearch status
dsearch doctor
```

## Documentation
- [Architecture](docs/ARCHITECTURE.md)
- [Configuration](docs/CONFIGURATION.md)
- [Local model setup](docs/MODELS.md)
- [Indexing reliability & resource controls](docs/INDEXING_RELIABILITY.md)
- [Launcher & external integration notes](docs/PERSONAL_KNOWLEDGE.md)
- [Roadmap](docs/ROADMAP.md)
