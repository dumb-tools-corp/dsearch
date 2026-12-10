# Launcher & external integration

> **Removal notice:** The loopback HTTP server (`dsearch serve`), calendar integration, and built-in personal knowledge tables (`web_pages`, `conversations`, `messages`) were removed starting in v0.2.2 and dropped automatically by the SQLite v11 migration. See [Roadmap](ROADMAP.md) for the planned companion-application ingestion boundary.

## Integrating launchers and external tools

Desktop launchers, scripts, and companion tools should invoke the `dsearch` CLI directly:

| Command | Purpose |
| --- | --- |
| `dsearch query "<query>" [--limit N] [--semantic] [--image PATH]` | Machine-readable JSON search results (including snippet, score, page/line, and preview path) |
| `dsearch search "<query>" --json [--explain]` | Same JSON payload via `search` |
| `dsearch status --json` | Daemon health, pause state, queue depths, and active resource limits |
| `dsearch index stats` | JSON index counts and sync status |
| `dsearch config show` / `dsearch config set <key> <value>` | Inspect or update validated `~/.config/dsearch/config.toml` settings |

Because `dsearch` uses SQLite in WAL mode, concurrent read queries from launchers run safely while the `dsearch daemon` indexes changes in the background.
