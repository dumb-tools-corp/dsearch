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
- [x] `cargo test --all-targets` on Windows (47/47 pass)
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
- [ ] Global hotkey + tray icon

### Phase 3: Windows parity
- [ ] Native watcher (`notify` crate / `ReadDirectoryChangesW`) behind `FsWatcher`
- [ ] Power status and CPU load guards (`GetSystemPowerStatus`, CPU sampling)
- [ ] Desktop integration: hotkey, notifications, clipboard, open with default app
- [ ] Windows theme detection (or drop for first release)
- [ ] Windows file identity without opening each file (currently `file_identity` opens the file on Windows; this slows large scans)

### Phase 4: Background indexing
- [x] The desktop app starts and stops the indexer (`dsearch-ui.exe indexer`)
- [ ] "Run indexer at sign-in" toggle creating or removing a scheduled task (no admin rights)
- [ ] UI reads indexer status over a named pipe
- [ ] OneDrive placeholder detection before the first full index

### Phase 5: Packaging
- [ ] Tauri NSIS installer
- [ ] Uninstall asks whether to keep or delete index and models
- [ ] Code signing

### Phase 6: Testing
- [ ] Unit tests for library and Tauri commands
- [ ] Windows CI
- [ ] Manual laptop test: sleep/resume, battery, OneDrive folder, first full index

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

## Known limitations of the current Phase 1 work

- The polling watcher re-walks the configured roots every 30 seconds. This is acceptable for a first build but should be replaced in Phase 3.
- Polling reports renames as delete plus create.
- `resolve_executable` on Windows tries `<name>` and `<name>.exe` in each `PATH` directory.
- Windows still uses `HyprlandDesktop` for OCR clipboard and notification actions. These calls will fail at runtime until Phase 3.
- Battery detection and CPU load guards are inactive on Windows until Phase 3.
