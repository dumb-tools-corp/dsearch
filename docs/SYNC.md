# Branch Sync Ledger (`alpha` V ↔ `main` Rust)

This repository maintains two active implementations in separate Git worktrees:

- **`alpha` (V + C++17 ONNX bridge)**: `~/Projects/dsearch` — feature/design lab written in V.
- **`main` (Rust + Tauri UI)**: `~/Projects/dsearch-rust` — production Rust implementation, Windows support, and desktop UI (`ui/`).

## Sync Checkpoints

Update these SHAs whenever changes are ported across branches:

- **Last `alpha` commit ported to `main`**: `b516da9` *(baseline before V rewrite — pending port of `33f00e7..HEAD`)*
- **Last `main` core commit backported to `alpha`**: `b0511cf` *(Windows/Tauri UI commits are `main`-only)*

## Porting Workflow (Diff-Based)

Never overwrite one branch with a whole-file translation from the other. Port small, focused commit ranges:

### `alpha` (V) → `main` (Rust)
1. Develop and verify the change on `alpha` (`make test && make build`) in a small commit.
2. Inspect only the new diff since the last ported SHA:
   ```bash
   git -C ~/Projects/dsearch diff <last-ported-sha>..alpha
   ```
3. In `~/Projects/dsearch-rust`, create a feature branch off `origin/main` (e.g. `git checkout -b port/v0.2.6`).
4. Translate only that diff into `main`'s Rust architecture (`src/domain`, `src/application`, `src/ports`, `src/adapters`, `src/cli`, `src/api.rs`) without disturbing `ui/`, IPC, or Windows platform code.
5. Verify with `cargo test` / `cargo check`, update the checkpoint SHA above, and open a PR to `main`.

### `main` (Rust) → `alpha` (V)
When a contributor merges a shared core behavior change on `main` (not Windows/Tauri-only), inspect `git show <merge-sha>` and port the equivalent logic to `alpha`, then update the backport SHA above.

## Intentionally Divergent Areas

- **`main`-only**: `ui/` (Tauri desktop app), `src/api.rs`, `src/ipc.rs`, `src/platform.rs`, Windows native watcher/tray/packaging.
- **`alpha`-only**: `cpp/` (C++17 ONNX FFI bridge), `v.mod`, V daemon/server implementation.

## Shared Contracts (Keep in Parity)

- CLI commands & flags (e.g. `--version`, `--lang`, query/filter flags)
- `config.toml` schema and defaults
- Query and filter syntax (`type:`, `filetype:`, `ext:`, etc.)
