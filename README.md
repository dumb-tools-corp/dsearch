# dsearch

Fast, local-first search engine for your files, PDFs, handwritten notes, calendars, contacts, ZIM archives, and images. Built as a headless CLI and background daemon that other apps and launchers can query in milliseconds.

- **Instant hybrid search:** combines full-text search (stemming, lemmatization, typo fallback) with local semantic embeddings.
- **Broad format support:** plain text/code, HTML, PDFs (including embedded figures), EPUB & Office docs, OpenZIM archives, `.ics` calendars, `.vcf` contacts, handwritten notes (`.scrvn`, `.xopp`, `.rnote`, `.svgz`, `.excalidraw`), and images (OCR + metadata + CLIP tagging).
- **Private & laptop-friendly:** 100% offline, pauses heavy ML on battery, and stays ~10 MB idle in the background.

## Quick Start

```sh
# 1. Fetch vendored C dependencies (PDFium, SQLite3, stb)
make fetch-deps

# 2. Build, install to ~/.local/bin/dsearch, and start the background daemon
make service

# 3. Download local AI models (MiniLM + OCR)
dsearch models download core
```

See [Installation](docs/INSTALL.md) and [Dependencies](docs/DEPENDENCIES.md) for details.

## Everyday Commands

```sh
dsearch find "carnot cycle efficiency"         # hybrid semantic + keyword search
dsearch find -t event "dentist"                # filter by type (event, contact, note, pdf, image...)
dsearch find --image photo.png                 # reverse image search
dsearch query "thermo" --limit 10              # JSON output for launchers/apps

dsearch index ~/Documents/notes                # index a file or folder (live progress)
dsearch reindex folder                         # interactive folder picker to rebuild
dsearch sync                                   # incremental sync of all configured folders
dsearch remove ~/Downloads/old                 # remove a path from the index
dsearch compact                                # defragment & shrink the database

dsearch models status                          # check installed ONNX models
dsearch status                                 # daemon health & index stats
dsearch doctor                                 # verify tools, models, and DB health
```

## License

AGPL-3.0-only
