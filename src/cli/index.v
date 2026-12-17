module cli

import json2
import os
import time
import app
import config
import fs
import ml
import store

fn make_sync_service(cfg &config.AppConfig, repo &store.SqliteIndexRepository, scanner &fs.WalkDirScanner, extractor &fs.CompositeTextExtractor, engine &ml.MlEngine, force_ml bool, verbose bool) app.SyncService {
	return app.SyncService{
		cfg:       cfg
		repo:      repo
		scanner:   scanner
		extractor: extractor
		ml:        engine
		force_ml:  force_ml
		verbose:   verbose
	}
}

pub fn run_sync(cfg &config.AppConfig, args []string) ! {
	if args.len > 0 && args[0] in ['-h', '--help'] {
		println('Usage: dsearch sync [OPTIONS]')
		println('  --verify             Re-hash unchanged files with BLAKE3 (slower, full integrity check)')
		println('  --force              Run embeddings & OCR even on battery / high CPU load')
		println('  --fast               (default) Trust nanosecond mtime + size on unchanged files')
		println('  --recover            Requeue interrupted model jobs')
		println('  --no-images          Skip background image OCR/tagging pass')
		println('  --images-only        Only process pending images (supports --limit N)')
		println('  --paths-file <FILE>  Sync only the newline-separated paths in FILE (deletes FILE after reading)')
		println('  --quiet              Suppress JSON summary output')
		return
	}
	mut repo := store.open_repo(cfg.db_path)!
	defer {
		repo.close()
	}
	scanner := make_scanner(cfg)
	extractor := make_extractor(cfg)
	mut engine := make_engine(cfg)
	defer {
		engine.free()
	}
	mut svc := make_sync_service(cfg, &repo, &scanner, &extractor, &engine, '--force' in args, false)
	app.install_stop_signals()
	if '--images-only' in args {
		processed := svc.sync_images(parse_limit_flag(args))!
		println('{"processed":${processed}}')
		return
	}
	if '--recover' in args {
		repo.recover_interrupted_jobs() or {}
	}
	mut paths_file := ''
	for i := 0; i + 1 < args.len; i++ {
		if args[i] == '--paths-file' {
			paths_file = args[i + 1]
			break
		}
	}
	summary := if paths_file.len > 0 {
		raw_paths := os.read_file(paths_file) or { '' }
		os.rm(paths_file) or {}
		target_paths := raw_paths.split_into_lines().map(it.trim_space()).filter(it.len > 0)
		svc.sync_paths(target_paths, '--no-images' !in args)!
	} else if '--verify' in args {
		svc.sync('--no-images' !in args)!
	} else {
		svc.sync_fast('--no-images' !in args)!
	}
	if '--quiet' !in args && '--no-images' !in args && '--force' !in args
		&& summary.pending_images > 0 && !svc.heavy_ml_guard().paused {
		svc.sync_images(0) or {}
	}
	if '--quiet' !in args {
		println(json2.encode(summary, prettify: true))
	}
}

pub fn run_index(cfg &config.AppConfig, args []string) ! {
	if args.len == 0 || args[0] in ['-h', '--help'] {
		println('Usage: dsearch index <PATH> [--no-images]')
		println('  Incrementally index a file or folder (semantic + embedded by default).')
		println('  Paths outside configured roots are pinned so daemon sync keeps them.')
		println('  Also supports: dsearch index stats | dsearch index compact')
		return
	}
	if args[0] == 'stats' {
		mut repo := store.open_repo_readonly(cfg.db_path)!
		defer {
			repo.close()
		}
		println(json2.encode(repo.stats()!, prettify: true))
		return
	}
	if args[0] == 'compact' {
		run_compact(cfg, args[1..])!
		return
	}
	target := os.real_path(config.expand_home(args[0], os.getenv_opt('HOME') or { '' }))
	if !os.exists(target) {
		return error('path does not exist: ${target}')
	}
	mut repo := store.open_repo(cfg.db_path)!
	defer {
		repo.close()
	}
	scanner := make_scanner(cfg)
	extractor := make_extractor(cfg)
	mut engine := make_engine(cfg)
	defer {
		engine.free()
	}
	// Explicit user index always runs embeddings/OCR immediately with live progress.
	println('${ansi_bold}Indexing:${ansi_reset} ${home_short(target)} ${ansi_dim}(semantic embeddings + OCR active)${ansi_reset}')
	started := time.now()
	mut svc := make_sync_service(cfg, &repo, &scanner, &extractor, &engine, true, true)
	app.install_stop_signals()
	summary := svc.sync_target(target, '--no-images' !in args)!
	secs := f64((time.now() - started).milliseconds()) / 1000.0
	skipped := if summary.total >= summary.updated { summary.total - summary.updated } else { 0 }
	println('${ansi_green}✓ Done${ansi_reset} in ${secs:.2f}s — scanned: ${summary.total}, updated: ${summary.updated}, unchanged: ${skipped}')
}

pub fn run_reindex(cfg &config.AppConfig, args []string) ! {
	if args.len > 0 && args[0] in ['-h', '--help'] {
		println('Usage: dsearch reindex <PATH | folder> [--no-images]')
		println('  Rebuild the index for a file or folder from scratch (semantic + embedded).')
		println('  Run `dsearch reindex folder` for an interactive picker of configured roots.')
		return
	}
	mut target := ''
	if args.len == 0 || args[0] == 'folder' {
		target = select_folder_tui('Select a configured folder to reindex:', cfg.search_roots)!
	} else {
		target = os.real_path(config.expand_home(args[0], os.getenv_opt('HOME') or { '' }))
	}
	if !os.exists(target) {
		return error('path does not exist: ${target}')
	}
	mut repo := store.open_repo(cfg.db_path)!
	defer {
		repo.close()
	}
	removed := repo.remove_prefix(target)!
	println('${ansi_bold}Reindexing:${ansi_reset} ${home_short(target)} ${ansi_dim}(cleared ${removed} entries · semantic embeddings + OCR active)${ansi_reset}')
	scanner := make_scanner(cfg)
	extractor := make_extractor(cfg)
	mut engine := make_engine(cfg)
	defer {
		engine.free()
	}
	started := time.now()
	mut svc := make_sync_service(cfg, &repo, &scanner, &extractor, &engine, true, true)
	app.install_stop_signals()
	summary := svc.sync_target(target, '--no-images' !in args)!
	secs := f64((time.now() - started).milliseconds()) / 1000.0
	println('${ansi_green}✓ Reindex complete${ansi_reset} in ${secs:.2f}s — scanned: ${summary.total}, indexed: ${summary.updated}, cleared: ${removed}')
}

pub fn run_remove(cfg &config.AppConfig, args []string) ! {
	if args.len == 0 || args[0] in ['-h', '--help'] {
		println('Usage: dsearch remove <PATH>')
		return
	}
	target := os.real_path(config.expand_home(args[0], os.getenv_opt('HOME') or { '' }))
	mut repo := store.open_repo(cfg.db_path)!
	defer {
		repo.close()
	}
	removed := repo.remove_prefix(target)!
	println('Removed ${removed} indexed entries under ${home_short(target)}')
}

pub fn run_compact(cfg &config.AppConfig, _ []string) ! {
	mut repo := store.open_repo(cfg.db_path)!
	defer {
		repo.close()
	}
	before := u64(os.file_size(cfg.db_path))
	converted := repo.compact_db()!
	after := u64(os.file_size(cfg.db_path))
	mut valid_keys := map[string]bool{}
	for p, meta in repo.load_file_records() or { map[string]store.FileRecordMeta{} } {
		if meta.content_hash.len >= 12 {
			valid_keys['${fs.hash_bytes_blake3(p.bytes())}-${meta.content_hash[..12]}'] = true
		}
	}
	pruned := fs.prune_preview_cache(cfg.state_dir, valid_keys)
	println('Compacted database: ${format_bytes(before)} -> ${format_bytes(after)} (quantized ${converted} vectors to SQ8, pruned ${pruned} orphaned preview cache entries)')
}

pub fn run_daemon(cfg &config.AppConfig, args []string) ! {
	app.install_stop_signals()
	mut watcher := fs.new_inotify_watcher(cfg.search_roots, cfg.settings.search.excluded_directories,
		cfg.settings.search.excluded_extensions, cfg.settings.search.include_hidden,
		cfg.settings.search.scan_max_depth)!
	defer {
		watcher.close()
	}
	mut wsvc := app.WatcherService{
		cfg:          cfg
		watcher:      &watcher
		spawn_images: '--no-images' !in args
	}
	wsvc.serve_forever()!
}

pub fn run_ocr(cfg &config.AppConfig, args []string) ! {
	if args.len < 2 || args[0] in ['-h', '--help'] {
		println('Usage: dsearch ocr <clip <ID> | file <PATH>> [--window <ADDR>] [--stdout]')
		return
	}
	mut window_addr := ''
	mut to_stdout := false
	for i := 2; i < args.len; i++ {
		if args[i] == '--window' && i + 1 < args.len {
			window_addr = args[i + 1]
			i++
		} else if args[i] == '--stdout' {
			to_stdout = true
		}
	}
	mut engine := make_engine(cfg)
	defer {
		engine.free()
	}
	match args[0] {
		'clip' { app.ocr_clipboard(&engine, args[1], window_addr, to_stdout)! }
		'file' { app.ocr_file(&engine, args[1], window_addr, to_stdout)! }
		else { return error('unknown ocr subcommand: ${args[0]}') }
	}
}
