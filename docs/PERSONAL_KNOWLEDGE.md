# Headless local API and knowledge storage

`dsearch` (v0.2.1) provides a headless loopback HTTP service (`dsearch serve`) alongside its SQLite personal knowledge tables (`web_pages`, `conversations`, `messages`) so external tools and desktop launchers can search local files, notes, calendars, and externally ingested plain-text knowledge through one unified index.

> **Scope note:** The bundled web frontend, browser extension, and local Ollama/RAG answer pipeline were removed in v0.2.1 so they can live in a dedicated downstream project. The underlying SQLite knowledge schema remains intact for external ingestion tools.

## Running the local HTTP service

~~~sh
dsearch serve
~~~

The service binds to `frontend.bind_address` (default `127.0.0.1:17891`).

## Endpoints

| Method & Path | Purpose |
| --- | --- |
| `GET /api/health` | Public liveness probe (`{"status":"ok"}`) |
| `GET /api/status` | Daemon health, queues, and resource pause state |
| `POST /api/pause` | Pause/resume heavy ML workers |
| `GET /api/search?q=...&limit=...&explain=...` | Full unified search with filters, page hits, snippets, and preview paths |
| `GET /api/launcher?q=...&limit=...&semantic=...` | Compact 5-field launcher projection (`title`, `path`, `kind`, `snippet`, `score`) |
| `GET /api/preview?kind=...&id=...&path=...` | File/OCR/saved-knowledge preview payload |
| `GET /api/calendar?from=...&days=...` | Local ICS & Evolution calendar events |
| `GET /api/events?since=...` | Daemon event stream cursor |
| `GET /api/settings` / `POST /api/settings` | Inspect or update validated `config.toml` keys |

## Authentication & security

- All routes except `/api/health` require `Authorization: Bearer <token>` matching `~/.local/state/dsearch/dsearch-api-token` (64 hex chars, `0600`).
- `Host` and `Origin` headers are validated against loopback only (`localhost`, `127.0.0.1`, `[::1]`).
- Mutating routes require `Content-Type: application/json`.
