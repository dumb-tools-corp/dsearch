# dsearch Roadmap & Scope Intentions

This document records the planned direction and scope boundaries for `dsearch`.

## 1. Detangle `dsearch` from Web Features *(Completed)*

- Removed the bundled HTTP server (`dsearch serve`), calendar integration, `[web]` / `[conversations]` configuration blocks, and legacy SQLite `web_*` / `conversations` / `messages` tables (dropped automatically in schema v11).
- Web capture, domain filtering, and browser/web-specific workflows live in a **separate companion application**, not inside `dsearch`.

## 2. Clean Ingestion Boundary for Companion Applications

- Keep `dsearch` focused on doing one thing well: **indexing content and providing fast hybrid search**.
- Allow external/companion applications to supply content to `dsearch` for indexing — for example, passing a saved web page or an AI chat transcript for indexing and search without embedding web-capture logic in `dsearch`.

## 3. Additional Indexable File Formats

Support passing files directly to `dsearch` for indexing in additional archival and web-content formats:

- **ZIM archives** (`.zim`)
- **Sitemaps** (XML sitemaps)
- **HTML documents** (`.html`, `.htm`)
