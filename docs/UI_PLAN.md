# Windows and Tauri UI plan

Branch: `feature/windows-tauri-ui`

## Decisions

- Desktop UI: Tauri 2. Frontend framework is still open (Svelte + Vite recommended).
- The Tauri Rust side calls `dsearch` as a library crate, so search runs in-process. No HTTP server is needed for the desktop app.
- Background indexing: scheduled task at logon first. A Windows service is a later option.
- Single writer: only the indexer writes the SQLite index. The UI reads.
- Index and model data follow platform conventions through the `dirs` crate. On Linux they resolve to the same paths as before.

## Phases

### Phase 0: Prerequisites
- [x] Rust MSVC toolchain, Cargo, Node 25 present
- [x] ML dependencies build on Windows (`ort`/ONNX Runtime, `fastembed`, `texo-ocr`, `pure-onnx-ocr`, bundled SQLite)
- [ ] Confirm `scrvn2write` and Poppler availability on Windows (handwritten notes and PDFs are disabled on Windows until then)

### Phase 1: Backend preparation
- [x] Platform helpers in `src/platform.rs` (file identity, process liveness, priority, detached child processes, RSS)
- [x] `FsWatcher` trait and `FsChangeEvent` in `src/ports/watcher.rs`
- [x] Polling watcher (`src/adapters/fs/poll.rs`) for non-Linux platforms
- [x] Linux inotify watcher gated to Linux
- [x] Paths use the `dirs` crate (config, state, models, home)
- [x] `doctor` skips the inotify check outside Linux
- [x] `cargo check --all-targets` passes on Windows
- [x] `cargo test --all-targets` on Windows (60/60 pass)
- [x] Split `src/lib.rs` (engine library) from `src/main.rs` (thin CLI)
- [x] `windows-latest` job in `.github/workflows/ci.yml`
- [ ] Linux build and tests still pass (needs a Linux machine or WSL)

Note: `cargo fmt --check` still reports diffs in six files that were already
unformatted on `main` (`text_extract.rs`, `repo/schema.rs`, `repo/search.rs`,
`query_service.rs`, `ranker.rs`, `search_cmd.rs`). Those are untouched here.

### Phase 2: Tauri app scaffold
- [x] Engine API for frontends: `dsearch::api::Engine` (`search`, `status`, `db_path`)
- [x] `AppConfig::load_from(path)` for explicit config selection
- [x] Tauri 2 project in `ui/` (Svelte 5 + Vite, TypeScript)
- [x] Commands: `search`, `status`, `db_path`, `open_path`
- [x] Search view: query box, result list, preview pane, status footer
- [x] `cargo check` and `cargo build` of `ui/src-tauri` pass; `dsearch-ui.exe` links
- [x] `npm run build` produces the frontend bundle
- [x] Runtime smoke test: app launches and stays up
- [x] `get_settings` / `update_setting` commands (reuse `config set` validation)
- [x] Settings view: roots, default limit, embeddings, battery pause
- [x] `preview` command (text previews, image and PDF/note page thumbnails)
- [x] Settings view for exclusions and resource limits (grouped form over all writable keys)
- [x] Global hotkey (Win+Shift+D toggles the window) + tray icon (show/hide, quit)

### Phase 3: Windows parity
- [x] Native watcher (`notify` crate / `ReadDirectoryChangesW`) behind `FsWatcher`, with the polling watcher as a fallback
- [x] Power status and CPU load guards (`GetSystemPowerStatus`, `GetSystemTimes` sampling)
- [x] Desktop integration: Windows clipboard image/text, balloon notifications, focus-and-paste, open with default app
- [x] Windows file identity from directory enumeration (`GetFileInformationByHandleEx`), with per-file open as fallback
- [ ] Windows theme detection (or drop for first release)

### Phase 4: Background indexing
- [x] The desktop app starts and stops the indexer (`dsearch-ui.exe indexer`)
- [x] "Start dsearch at sign-in" toggle using the HKCU `Run` key (no admin rights)
- [x] UI reads live indexer status over a local channel (named pipe on Windows, socket on Unix), falling back to `daemon-state.json`
- [x] OneDrive / cloud placeholder detection (`FILE_ATTRIBUTE_OFFLINE`/`RECALL_ON_*`), skipped by default so indexing does not download files

### Phase 5: Packaging
- [x] Tauri NSIS installer (and MSI) produced by `npm run tauri build`
- [x] NSIS hooks stop the app and its detached indexer before install, so an
      upgrade can replace the executable
- [x] Uninstall asks whether to keep or delete index, config and models
- [ ] Code signing

### Phase 6: Testing
- [x] Unit tests for the library (60) and the autostart Tauri command
- [x] Windows CI
- [ ] Manual laptop test: sleep/resume, battery, OneDrive folder, first full index

## Measured performance

Windows 11, release build, December 2026. Reproduce with
`cargo run --release --example scan_bench` (optionally `BENCH_FILES`,
`BENCH_DIRS`, and `DSEARCH_BENCH_CONFIG`).

Scan of 12,120 entries (12,000 files, 2.4 MiB, 120 directories):

| Path | Time | Throughput |
| --- | --- | --- |
| Legacy per-file identity (open/close each file) | 1.49–1.57 s | 7.6–8.1k files/s |
| New directory identity (`GetFileInformationByHandleEx`) | 0.59–0.62 s | 19.4–20.4k files/s |
| Directory enumeration alone | 0.41–0.46 s | 26–30k entries/s |

The scan path is **2.4–2.7× faster**. Identity, attributes and the
placeholder decision now come from one enumeration per directory instead of
one file handle per entry; the per-file open remains only as a fallback.

Status channel (named pipe): 100 queries, avg **0.35–0.40 ms**, p50 0.32–0.37 ms,
p95 0.55–0.64 ms, no missed responses. The UI therefore reads live daemon state
without waiting for the next 5-second heartbeat.

Indexing and search on a generated 5,000-file corpus (small Markdown files;
the default `search.scan_max_results` is 5,000, so only 5,000 of 12,000 files
were admitted):

| Operation | Result |
| --- | --- |
| First `index sync` (5,000 files) | 316 s (~16 files/s) |
| Second `index sync` (no changes) | 0.57 s |
| Search, term with no matches | 30.6 ms avg (p50 30.5, p95 35.9) |
| Search, term matching all 5,000 | 126 ms avg (p50 122, p95 186) |
| Repository open (schema init), dev build | 10.5 ms |
| Knowledge store open, dev build | 2.6 ms |

The scan optimisation does not affect these numbers; they are ranked/DB work.
Two follow-ups are visible from this data: batch index writes or a single
transaction per sync (the first index is ~16 files/s), and avoid re-running
schema initialisation plus opening two connections on every query (the fixed
search overhead). Neither is in the current scope; they are recorded here so
the next optimisation pass can target them.

## Fixes from the first UI review

- `after:` filters compared second-scale dates against nanosecond file mtimes and
  therefore never filtered anything. `mtime_seconds()` now normalises at every
  call site; `UnifiedSearchHit::updated_at` is seconds.
- Result snippets started with the filename because the snippet window was taken
  from `title + body`. Snippets are now extracted from the body only; the title
  is still used for phrase detection.
- The preview pane rendered "Invalid Date" for missing/invalid timestamps.
  `formatDate()` now returns `null` instead of an invalid date.
- The status footer dumped raw JSON. It now shows a one-line summary
  (indexed files, daemon state, pause reason, queues).

## Known limitations

- The polling watcher (fallback only; used if the native watcher cannot start) re-walks the configured roots every 30 seconds and reports renames as delete plus create.
- Cloud placeholder detection relies on Windows file attributes. A file that is dehydrated but does not carry `OFFLINE`/`RECALL_ON_*` (some third-party clients) is still read.
- `resolve_executable` on Windows tries `<name>` and `<name>.exe` in each `PATH` directory.
- Windows notifications use a short-lived `NotifyIcon` balloon rather than a WinRT toast, so they do not appear in the Action Center.
- The CPU guard on Windows samples overall machine utilisation, not a 1-minute load average; the first sample after startup returns `None` until a second sample is available.
- OCR "focus and paste" targets a numeric window handle or a window title; the UI does not yet capture the previously focused window.
- `cargo fmt --check` still reports diffs in six files that were already
  unformatted on `main` (`text_extract.rs`, `repo/schema.rs`, `repo/search.rs`,
  `query_service.rs`, `ranker.rs`, `search_cmd.rs`). Those are untouched here.
