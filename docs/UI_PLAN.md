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
- [ ] Windows theme detection (or drop for first release)
- [ ] Windows file identity without opening each file (currently `file_identity` opens the file on Windows; this slows large scans)

### Phase 4: Background indexing
- [x] The desktop app starts and stops the indexer (`dsearch-ui.exe indexer`)
- [x] "Start dsearch at sign-in" toggle using the HKCU `Run` key (no admin rights)
- [ ] UI reads indexer status over a named pipe (currently re-reads `daemon.pid`/`daemon-state.json` on demand)
- [ ] OneDrive placeholder detection before the first full index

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
- `resolve_executable` on Windows tries `<name>` and `<name>.exe` in each `PATH` directory.
- Windows notifications use a short-lived `NotifyIcon` balloon rather than a WinRT toast, so they do not appear in the Action Center.
- The CPU guard on Windows samples overall machine utilisation, not a 1-minute load average; the first sample after startup returns `None` until a second sample is available.
- OCR "focus and paste" targets a numeric window handle or a window title; the UI does not yet capture the previously focused window.
- `cargo fmt --check` still reports diffs in six files that were already
  unformatted on `main` (`text_extract.rs`, `repo/schema.rs`, `repo/search.rs`,
  `query_service.rs`, `ranker.rs`, `search_cmd.rs`). Those are untouched here.
