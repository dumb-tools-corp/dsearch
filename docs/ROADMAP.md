# dsearch Roadmap & Scope Intentions

This document records the planned direction and scope boundaries for `dsearch`.

## 1. Detangle `dsearch` from Web Features

- Remove all remaining references, configuration (`[web]` — `enabled`, `auto_index`, `allow_domains`, `exclude_domains`, `exclude_patterns`, snapshots, visits, versioning), and web-capture features from `dsearch`.
- Web capture, domain filtering, and browser/web-specific workflows belong in a **separate companion application**, not inside `dsearch`.

## 2. Clean Ingestion Boundary for Companion Applications

- `dsearch` should stay focused on doing one thing well: **indexing content and providing fast hybrid search**.
- External/companion applications will leverage `dsearch` by supplying content for it to index — for example, passing a saved web page or an AI chat page to `dsearch`, which indexes it and makes it searchable without `dsearch` needing built-in web-capture logic.

## 3. Additional Indexable File Formats

Support passing files directly to `dsearch` for indexing in additional archival and web-content formats:

- **ZIM archives** (`.zim`)
- **Sitemaps** (XML sitemaps)
- **HTML documents** (`.html`, `.htm`)
