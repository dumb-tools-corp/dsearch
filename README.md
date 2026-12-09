# dsearch (0.2.5)

Local-first file, document, handwritten-note, OCR, and multimodal semantic desktop search engine written in **V** with a minimal **C++17 ONNX Runtime** FFI bridge.

## Architecture
- **Pure V (`src/`):** CLI, TOML configuration (`~/.config/dsearch/config.toml`), tokenizer (math symbol aliases + 2-letter/English stopwords), TF-IDF (`MAX_DOC_TERMS = 4000`), BM25 + zero-allocation ranker, inline filters (`type:`, `ext:`, `in:`, `after:`), resilient ZIP/Deflate + structured XML/XHTML extractor (`epub`, `docx`, `pptx`, `xlsx`, `odt`/`ods`/`odp`/`odg`/`odf`), Poppler & `scrvn2write` extractors, binary PNG/GIF/WEBP/JPEG header parser, SQLite v11 repository & FTS5 (`files_fts`, `pdf_pages_fts`, `pdf_pages_trigram`), Linux `inotify` daemon, and Hyprland OCR clipboard workflow.
- **C++17 FFI (`cpp/`):** Minimal `extern "C"` bridge strictly for ONNX Runtime inference (`AllMiniLML6V2Q` WordPiece embeddings, `CLIP ViT-B/32` BPE text & vision embeddings via `stb_image.h`, and `PP-OCR` det/rec printed & handwriting OCR with idle unloading).

## Build, Test & Install
```sh
make test
make release
make install
make service
```

## Quick Usage
```sh
dsearch --version
dsearch search "type:pdf thermodynamics" --semantic --explain
dsearch query "type:image diagram" --limit 5
dsearch status
dsearch doctor
```
