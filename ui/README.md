# dsearch desktop UI (Tauri)

Windows desktop frontend for the `dsearch` engine. The Rust shell links the
engine crate directly (`dsearch = { path = "../.." }`), so search runs
in-process and no HTTP server is required.

## Requirements

- Rust MSVC toolchain
- Node.js 20+
- WebView2 runtime (preinstalled on Windows 11)

## Run in development

```powershell
cd ui
npm.cmd install
npm.cmd run tauri dev
```

## Build

```powershell
cd ui
npm.cmd run tauri build
```

Build artifacts are shared with the engine crate at the repo root through
`src-tauri/.cargo/config.toml` (`target-dir = "../../target"`), so the large ML
dependencies are compiled only once.

## Layout

| Path | Purpose |
| --- | --- |
| `src/App.svelte` | Search view: query box, result list, preview pane, status |
| `src/lib/api.ts` | Typed wrappers around the Tauri commands |
| `src-tauri/src/lib.rs` | Commands: `search`, `status`, `db_path`, `open_path` |
| `src-tauri/tauri.conf.json` | Window and bundle configuration |

## Notes

- Commands are thin adapters over `dsearch::api::Engine`.
- Only the indexer writes the SQLite index. The UI opens it read-only through
  the engine's search path.
- `beforeDevCommand`/`beforeBuildCommand` use `npm.cmd` because PowerShell on
  this machine blocks `npm.ps1`. Adjust if your environment differs.
- Settings and preview commands are not implemented yet; see
  `docs/UI_PLAN.md` Phase 2.
