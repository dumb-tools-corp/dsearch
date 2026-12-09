module cli

import json2
import os
import strings
import time
import app
import config
import store
import domain
import server
import fs
import ml
import net.http { Request, Response, Server }

const ansi_reset = '\x1b[0m'
const ansi_bold = '\x1b[1m'
const ansi_dim = '\x1b[2m'
const ansi_green = '\x1b[32m'
const ansi_yellow = '\x1b[33m'
const ansi_red = '\x1b[31m'

fn home_short(p string) string {
	home := os.getenv_opt('HOME') or { '' }
	if home.len > 0 && p.starts_with(home) {
		return '~' + p[home.len..]
	}
	return p
}

fn format_bytes(b u64) string {
	if b >= 1_073_741_824 {
		return '${f64(b) / 1_073_741_824.0:.1f} GB'
	}
	if b >= 1_048_576 {
		return '${f64(b) / 1_048_576.0:.1f} MB'
	}
	if b >= 1024 {
		return '${f64(b) / 1024.0:.1f} KB'
	}
	return '${b} B'
}

fn highlight_snippet(snip string, query_tokens []string, use_color bool) string {
	if !use_color || query_tokens.len == 0 || snip.len == 0 {
		return snip
	}
	mut tok_set := map[string]bool{}
	for t in query_tokens {
		if t.runes().len >= 2 {
			tok_set[t] = true
		}
	}
	if tok_set.len == 0 {
		return snip
	}
	mut out := strings.new_builder(snip.len + 64)
	mut cur := []rune{}
	flush := fn [mut out, mut cur, tok_set] () {
		if cur.len == 0 {
			return
		}
		word := cur.string()
		lower := word.to_lower()
		mut matched := tok_set[lower]
		if !matched && lower.runes().len >= 4 {
			for k, _ in tok_set {
				if k.runes().len >= 4 && lower.starts_with(k) {
					matched = true
					break
				}
			}
		}
		if matched {
			out.write_string('${ansi_bold}${ansi_yellow}${word}${ansi_reset}')
		} else {
			out.write_string(word)
		}
		cur.clear()
	}
	for r in snip.runes() {
		if (r >= `a` && r <= `z`) || (r >= `A` && r <= `Z`) || (r >= `0` && r <= `9`) || r == `_` {
			cur << r
		} else {
			flush()
			out.write_string(r.str())
		}
	}
	flush()
	return out.str()
}

fn print_human_hits(hits []domain.SearchHit, query_text string, explain bool, use_color bool, elapsed_ms i64) {
	if hits.len == 0 {
		println('No matches found (${elapsed_ms} ms).')
		return
	}
	q_tokens := domain.tokenize_content(query_text)
	for i, hit in hits {
		idx := i + 1
		mut meta_parts := [hit.source]
		if hit.page > 0 {
			meta_parts << 'p.${hit.page}'
		}
		if hit.line > 0 {
			meta_parts << 'L${hit.line}'
		}
		if !hit.is_dir && hit.size > 0 {
			meta_parts << format_bytes(hit.size)
		}
		meta_parts << 'score ${hit.score:.1f}'
		meta := meta_parts.join(' · ')
		if use_color {
			println('${ansi_bold}${ansi_red}${idx}.${ansi_reset} ${ansi_bold}${hit.name}${ansi_reset} ${ansi_dim}[${meta}]${ansi_reset}')
			println('   ${ansi_green}${home_short(hit.path)}${ansi_reset}')
		} else {
			println('${idx}. ${hit.name} [${meta}]')
			println('   ${home_short(hit.path)}')
		}
		if hit.snippet.len > 0 {
			hl := highlight_snippet(hit.snippet, q_tokens, use_color)
			println('   ${hl}')
		}
		if explain {
			exp := if hit.has_explain {
				domain.format_score_explanation(&hit.explain)
			} else {
				'score=${hit.score:.2f}'
			}
			if use_color {
				println('   ${ansi_dim}${exp}${ansi_reset}')
			} else {
				println('   ${exp}')
			}
		}
		println('')
	}
	if use_color {
		println('${ansi_dim}${hits.len} results in ${elapsed_ms} ms${ansi_reset}')
	} else {
		println('${hits.len} results in ${elapsed_ms} ms')
	}
}

struct SearchOpts {
mut:
	query_parts []string
	limit       int
	mode        string = 'all'
	semantic    bool
	no_semantic bool
	explain     bool
	plain       bool
	as_json     bool
	no_color    bool
	image_path  string
}

fn parse_search_opts(args []string, default_limit int) !SearchOpts {
	mut opts := SearchOpts{
		limit: default_limit
	}
	mut i := 0
	for i < args.len {
		a := args[i]
		match a {
			'-n', '--limit' {
				if i + 1 >= args.len {
					return error('missing value for ${a}')
				}
				i++
				opts.limit = args[i].int()
				if opts.limit < 1 {
					opts.limit = 1
				}
			}
			'-m', '--mode' {
				if i + 1 >= args.len {
					return error('missing value for ${a}')
				}
				i++
				opts.mode = args[i]
			}
			'--semantic' {
				opts.semantic = true
				opts.no_semantic = false
			}
			'--no-semantic' {
				opts.no_semantic = true
				opts.semantic = false
			}
			'--explain' {
				opts.explain = true
			}
			'--plain' {
				opts.plain = true
			}
			'--json' {
				opts.as_json = true
			}
			'--no-color' {
				opts.no_color = true
			}
			'--image' {
				if i + 1 >= args.len {
					return error('missing value for --image')
				}
				i++
				opts.image_path = args[i]
			}
			else {
				if a.starts_with('--limit=') {
					opts.limit = a.all_after('--limit=').int()
				} else if a.starts_with('--mode=') {
					opts.mode = a.all_after('--mode=')
				} else if a.starts_with('--image=') {
					opts.image_path = a.all_after('--image=')
				} else if a == '-h' || a == '--help' {
					return error('HELP_SEARCH')
				} else {
					opts.query_parts << a
				}
			}
		}
		i++
	}
	return opts
}

struct SearchHitJson {
	path     string
	name     string
	source   string
	score    f64
	vec      f64
	fts      f64
	coverage f64
	phrase   bool
	snippet  string
	is_dir   bool                   @[json: 'isDir']
	page     ?int                   @[omitempty]
	line     ?int                   @[omitempty]
	preview  string                 @[omitempty]
	mtime    ?i64                   @[omitempty]
	size     ?u64                   @[omitempty]
	explain  ?domain.ScoreBreakdown @[omitempty]
}

fn to_search_hit_json(h &domain.SearchHit, include_explain bool) SearchHitJson {
	return SearchHitJson{
		path:     h.path
		name:     h.name
		source:   h.source
		score:    h.score
		vec:      h.vec
		fts:      h.fts
		coverage: h.coverage
		phrase:   h.phrase
		snippet:  h.snippet
		is_dir:   h.is_dir
		page:     if h.page > 0 { h.page } else { none }
		line:     if h.line > 0 { h.line } else { none }
		preview:  h.preview
		mtime:    if h.mtime != 0 { h.mtime } else { none }
		size:     if h.size > 0 { h.size } else { none }
		explain:  if include_explain && h.has_explain { h.explain } else { none }
	}
}

pub fn serve() ! {
	server.start_server()
	addr := server.get_server_addr()!

	println('Server Started at: ${addr}')
}

pub fn run_search(cfg &config.AppConfig, args []string, is_query_cmd bool) ! {
	opts := parse_search_opts(args, cfg.settings.search.default_limit) or {
		if err.msg() == 'HELP_SEARCH' {
			println('Usage: dsearch search [OPTIONS] <QUERY...>')
			println('  -n, --limit <N>       Maximum results (default: ${cfg.settings.search.default_limit})')
			println('  -m, --mode <MODE>     all | files | content (default: all)')
			println('      --semantic        Force hybrid dense vector + lexical RRF')
			println('      --no-semantic     Disable dense vector channel (pure lexical)')
			println('      --explain         Show per-channel score breakdown')
			println('      --plain           Tab-separated output (path, source, name, snippet)')
			println('      --json            JSON array output')
			println('      --no-color        Disable ANSI colors')
			println('      --image <PATH>    Reverse image search via CLIP ViT-B/32')
			return
		}
		return err
	}

	started := time.now()
	mut repo := store.open_repo(cfg.db_path)!
	mut engine := ml.new_ml_engine(cfg.models_dir, cfg.settings.models.ocr_printed, cfg.settings.models.ocr_handwriting,
		cfg.inference_threads, cfg.settings.resources.model_idle_timeout_seconds)
	defer {
		engine.free()
	}
	qsvc := app.QueryService{
		repo: &repo
		ml:   &engine
	}

	raw_query := opts.query_parts.join(' ').trim_space()
	parsed := domain.parse_query(raw_query)

	use_semantic := if opts.no_semantic {
		false
	} else if opts.semantic {
		true
	} else {
		cfg.embeddings_enabled
	}

	mut hits := if opts.image_path.len > 0 {
		qsvc.search_image(opts.image_path, opts.limit)!
	} else {
		qsvc.search_parsed(&parsed, opts.limit, opts.mode, use_semantic)!
	}

	if is_query_cmd || opts.as_json {
		app.populate_hit_previews(mut hits, cfg)
	}

	elapsed_ms := (time.now() - started).milliseconds()
	if opts.plain {
		for h in hits {
			println(app.format_hit_plain(&h, opts.explain))
		}
		return
	}
	if is_query_cmd || opts.as_json {
		mut out := []SearchHitJson{cap: hits.len}
		for h in hits {
			out << to_search_hit_json(&h, opts.explain)
		}
		println(json2.encode(out))
		return
	}
	use_color := !opts.no_color && os.is_atty(1) > 0 && os.getenv_opt('NO_COLOR') == none
	print_human_hits(hits, parsed.text, opts.explain, use_color, elapsed_ms)
}

pub fn run_index(cfg &config.AppConfig, args []string) ! {
	if args.len == 0 || args[0] == '-h' || args[0] == '--help' {
		println('Usage: dsearch index <sync|sync-images|embed|stats> [OPTIONS]')
		return
	}
	sub := args[0]
	rest := args[1..]

	mut repo := store.open_repo(cfg.db_path)!
	match sub {
		'stats' {
			running := is_img_sync_running(cfg.img_lock_path)
			st := repo.stats(running)!
			println(json2.encode(st, prettify: true))
		}
		'sync' {
			no_images := '--no-images' in rest
			scanner := fs.new_scanner(cfg.search_roots, cfg.settings.search.excluded_directories,
				cfg.settings.search.excluded_extensions, cfg.settings.search.include_hidden)
			extractor := fs.CompositeTextExtractor{
				images:    cfg.settings.indexing.images
				notes:     cfg.settings.indexing.notes
				documents: cfg.settings.indexing.documents
			}
			mut engine := ml.new_ml_engine(cfg.models_dir, cfg.settings.models.ocr_printed,
				cfg.settings.models.ocr_handwriting, cfg.inference_threads, cfg.settings.resources.model_idle_timeout_seconds)
			defer {
				engine.free()
			}
			mut sync_svc := app.SyncService{
				cfg:       cfg
				repo:      &repo
				scanner:   &scanner
				extractor: &extractor
				ml:        &engine
			}
			summary := sync_svc.sync(!no_images)!
			println(json2.encode(summary, prettify: true))
		}
		'sync-images' {
			mut limit := 0
			for i := 0; i < rest.len; i++ {
				if (rest[i] == '--limit' || rest[i] == '-n') && i + 1 < rest.len {
					limit = rest[i + 1].int()
					i++
				}
			}
			scanner := fs.new_scanner(cfg.search_roots, cfg.settings.search.excluded_directories,
				cfg.settings.search.excluded_extensions, cfg.settings.search.include_hidden)
			extractor := fs.CompositeTextExtractor{
				images:    cfg.settings.indexing.images
				notes:     cfg.settings.indexing.notes
				documents: cfg.settings.indexing.documents
			}
			mut engine := ml.new_ml_engine(cfg.models_dir, cfg.settings.models.ocr_printed,
				cfg.settings.models.ocr_handwriting, cfg.inference_threads, cfg.settings.resources.model_idle_timeout_seconds)
			defer {
				engine.free()
			}
			mut sync_svc := app.SyncService{
				cfg:       cfg
				repo:      &repo
				scanner:   &scanner
				extractor: &extractor
				ml:        &engine
			}
			processed := sync_svc.sync_images(limit)!
			println('{"processed":${processed}}')
		}
		'embed' {
			mut limit := 0
			for i := 0; i < rest.len; i++ {
				if (rest[i] == '--limit' || rest[i] == '-n') && i + 1 < rest.len {
					limit = rest[i + 1].int()
					i++
				}
			}
			extractor := fs.CompositeTextExtractor{
				images:    cfg.settings.indexing.images
				notes:     cfg.settings.indexing.notes
				documents: cfg.settings.indexing.documents
			}
			mut engine := ml.new_ml_engine(cfg.models_dir, cfg.settings.models.ocr_printed,
				cfg.settings.models.ocr_handwriting, cfg.inference_threads, cfg.settings.resources.model_idle_timeout_seconds)
			defer {
				engine.free()
			}
			docs, imgs, failed := app.embed_existing(&repo, &extractor, &engine, cfg, limit)!
			println('{"documents":${docs},"images":${imgs},"failed":${failed}}')
		}
		else {
			return error('unknown index subcommand: ${sub}')
		}
	}
}

pub fn run_daemon(cfg &config.AppConfig, args []string) ! {
	no_images := '--no-images' in args
	app.install_stop_signals()

	mut repo := store.open_repo(cfg.db_path)!
	scanner := fs.new_scanner(cfg.search_roots, cfg.settings.search.excluded_directories,
		cfg.settings.search.excluded_extensions, cfg.settings.search.include_hidden)
	extractor := fs.CompositeTextExtractor{
		images:    cfg.settings.indexing.images
		notes:     cfg.settings.indexing.notes
		documents: cfg.settings.indexing.documents
	}
	mut engine := ml.new_ml_engine(cfg.models_dir, cfg.settings.models.ocr_printed, cfg.settings.models.ocr_handwriting,
		cfg.inference_threads, cfg.settings.resources.model_idle_timeout_seconds)
	defer {
		engine.free()
	}
	mut sync_svc := app.SyncService{
		cfg:       cfg
		repo:      &repo
		scanner:   &scanner
		extractor: &extractor
		ml:        &engine
	}
	mut watcher := fs.new_inotify_watcher(cfg.search_roots, cfg.settings.search.excluded_directories,
		cfg.settings.search.include_hidden, cfg.settings.search.scan_max_depth)!
	defer {
		watcher.close()
	}

	mut wsvc := app.WatcherService{
		cfg:          cfg
		repo:         &repo
		sync_service: &sync_svc
		watcher:      &watcher
		spawn_images: !no_images
	}
	wsvc.serve_forever()!
}

pub fn run_ocr(cfg &config.AppConfig, args []string) ! {
	if args.len < 2 {
		println('Usage: dsearch ocr <clip <ID> | file <PATH>> [--window <ADDR>] [--math]')
		return
	}
	sub := args[0]
	target := args[1]
	mut window_addr := ''
	mut math_mode := false
	for i := 2; i < args.len; i++ {
		if args[i] == '--window' && i + 1 < args.len {
			window_addr = args[i + 1]
			i++
		} else if args[i] == '--math' {
			math_mode = true
		}
	}
	mut engine := ml.new_ml_engine(cfg.models_dir, cfg.settings.models.ocr_printed, cfg.settings.models.ocr_handwriting,
		cfg.inference_threads, cfg.settings.resources.model_idle_timeout_seconds)
	defer {
		engine.free()
	}
	match sub {
		'clip' {
			app.ocr_clipboard(&engine, target, window_addr, math_mode)!
		}
		'file' {
			app.ocr_file(&engine, target, window_addr, math_mode)!
		}
		else {
			return error('unknown ocr subcommand: ${sub}')
		}
	}
}

fn is_img_sync_running(lock_path string) bool {
	raw := os.read_file(lock_path) or { return false }
	pid := raw.trim_space().int()
	return app.is_pid_alive(pid)
}

struct StatusDaemonJson {
	running               bool
	healthy               bool
	pid                   int
	uptime_seconds        u64
	last_heartbeat        u64
	models_unloaded_total u64
}

struct StatusPauseJson {
	paused                bool
	reason                ?string
	on_battery            bool
	pause_on_battery      bool
	load_per_core         f64
	max_cpu_load_per_core f64
}

struct StatusQueuesJson {
	indexed_files      int
	image_sync_running bool
	active_workers     int
	max_workers        int
	embedding_pending  int
	pdf_queued         int
	pdf_processing     int
	ocr_queued         int
	ocr_processing     int
	ocr_failed         int
}

struct StatusResourcesJson {
	embeddings_enabled         bool
	inference_threads          int
	max_workers                int
	nice_level                 int
	ionice_idle                bool
	model_idle_timeout_seconds u64
}

struct StatusReportJson {
	version   string
	daemon    StatusDaemonJson
	pause     StatusPauseJson
	queues    StatusQueuesJson
	resources StatusResourcesJson
}

pub fn run_status(cfg &config.AppConfig, args []string) ! {
	as_json := '--json' in args
	mut daemon_pid := 0
	if raw := os.read_file(cfg.daemon_pid_path) {
		daemon_pid = raw.trim_space().int()
	}
	daemon_alive := app.is_pid_alive(daemon_pid)
	dstate := app.read_daemon_state(cfg.daemon_state_path)
	now_sec := app.unix_now()
	mut last_hb := u64(0)
	mut uptime := u64(0)
	mut unloaded_total := u64(0)
	mut active_workers := 0
	if st := dstate {
		last_hb = st.last_heartbeat
		if daemon_alive && now_sec >= st.started_at && st.started_at > 0 {
			uptime = now_sec - st.started_at
		}
		unloaded_total = st.models_unloaded_total
		active_workers = st.active_workers
	}
	healthy := daemon_alive && (last_hb == 0 || (now_sec >= last_hb && now_sec - last_hb <= 60))
	guard := app.evaluate_heavy_ml_pause(&cfg.settings.resources, cfg.state_dir)

	mut indexed_files := 0
	mut pdf_pages := 0
	mut embeddings := 0
	mut embed_chunks := 0
	mut embed_pending := 0
	mut images := 0
	mut queued_jobs := 0
	mut failed_jobs := 0
	mut pdf_queued := 0
	mut pdf_processing := 0
	mut ocr_queued := 0
	mut ocr_processing := 0
	mut ocr_failed := 0
	mut db_bytes := u64(0)

	if os.is_file(cfg.db_path) {
		db_bytes = u64(os.file_size(cfg.db_path))
		mut db := store.open_db(cfg.db_path)!
		defer {
			db.close() or {}
		}
		indexed_files = sql db {
			select count from store.FileRow
		} or { 0 }
		pdf_pages = sql db {
			select count from store.PdfPageRow
		} or { 0 }
		embeddings = db.q_int('SELECT COUNT(DISTINCT path) FROM embedding_vectors') or { 0 }
		embed_chunks = sql db {
			select count from store.EmbeddingVectorRow
		} or { 0 }
		embed_pending = db.q_int("SELECT COUNT(*) FROM doc_meta dm
			LEFT JOIN (SELECT DISTINCT path FROM embedding_vectors WHERE model_id = '${ml.text_model_id}' AND modality = 'text') ev
			ON ev.path = dm.path
			WHERE dm.has_body = 1 AND ev.path IS NULL") or { 0 }
		images = sql db {
			select count from store.ImageCacheRow
		} or { 0 }
		queued_jobs = sql db {
			select count from store.ModelJobRow where status == 'queued' || status == 'processing'
		} or { 0 }
		failed_jobs = sql db {
			select count from store.ModelJobRow where status == 'failed'
		} or { 0 }
		pdf_queued = sql db {
			select count from store.ModelJobRow where task == 'pdf_ocr' && status == 'queued'
		} or { 0 }
		pdf_processing = sql db {
			select count from store.ModelJobRow where task == 'pdf_ocr' && status == 'processing'
		} or { 0 }
		ocr_queued = sql db {
			select count from store.ModelJobRow where task == 'image_ocr' && status == 'queued'
		} or { 0 }
		ocr_processing = sql db {
			select count from store.ModelJobRow where task == 'image_ocr' && status == 'processing'
		} or { 0 }
		ocr_failed = sql db {
			select count from store.ModelJobRow where task == 'image_ocr' && status == 'failed'
		} or { 0 }
	}

	if as_json {
		rep := StatusReportJson{
			version:   config.app_version
			daemon:    StatusDaemonJson{
				running:               daemon_alive
				healthy:               healthy
				pid:                   daemon_pid
				uptime_seconds:        uptime
				last_heartbeat:        last_hb
				models_unloaded_total: unloaded_total
			}
			pause:     StatusPauseJson{
				paused:                guard.paused
				reason:                if guard.reason.len > 0 { guard.reason } else { none }
				on_battery:            guard.on_battery
				pause_on_battery:      cfg.settings.resources.pause_on_battery
				load_per_core:         guard.load_per_core
				max_cpu_load_per_core: cfg.settings.resources.max_cpu_load_per_core
			}
			queues:    StatusQueuesJson{
				indexed_files:      indexed_files
				image_sync_running: is_img_sync_running(cfg.img_lock_path)
				active_workers:     active_workers
				max_workers:        cfg.settings.resources.max_workers
				embedding_pending:  embed_pending
				pdf_queued:         pdf_queued
				pdf_processing:     pdf_processing
				ocr_queued:         ocr_queued
				ocr_processing:     ocr_processing
				ocr_failed:         ocr_failed
			}
			resources: StatusResourcesJson{
				embeddings_enabled:         cfg.embeddings_enabled
				inference_threads:          cfg.inference_threads
				max_workers:                cfg.settings.resources.max_workers
				nice_level:                 cfg.settings.resources.nice_level
				ionice_idle:                cfg.settings.resources.ionice_idle
				model_idle_timeout_seconds: cfg.settings.resources.model_idle_timeout_seconds
			}
		}
		println(json2.encode(rep, prettify: true))
		return
	}

	println('dsearch ${config.app_version}')
	daemon_str := if daemon_alive { 'running (pid ${daemon_pid})' } else { 'stopped' }
	println('  Daemon:        ${daemon_str}')
	pause_str := if guard.paused { 'paused (${guard.reason})' } else { 'active' }
	println('  Heavy ML:      ${pause_str} (battery=${guard.on_battery}, load/core=${guard.load_per_core:.2f})')
	println('  Indexed files: ${indexed_files} (${pdf_pages} PDF/note pages, ${images} cached images)')
	println('  Embeddings:    ${embeddings} files / ${embed_chunks} chunks (${embed_pending} text docs pending)')
	println('  Model jobs:    ${queued_jobs} queued, ${failed_jobs} failed')
	println('  Database:      ${home_short(cfg.db_path)} (${format_bytes(db_bytes)})')
}

pub fn run_doctor(cfg &config.AppConfig, args []string) ! {
	fix := '--fix' in args
	println('dsearch ${config.app_version} doctor')
	println('')

	// 1. Config & roots
	cfg_exists := os.is_file(cfg.config_path)
	println('[config] ${home_short(cfg.config_path)} (${if cfg_exists {
		'found'
	} else {
		'defaults'
	}})')
	for r in cfg.search_roots {
		ok := os.is_dir(r)
		println('  root ${home_short(r)}: ${if ok { 'OK' } else { 'MISSING' }}')
	}

	// 2. External tools
	println('\n[tools]')
	for bin in ['pdfinfo', 'pdftotext', 'pdftoppm', cfg.settings.indexing.notes.binary, 'wl-copy',
		'cliphist'] {
		if found := config.resolve_executable(bin) {
			println('  ${bin}: OK (${found})')
		} else {
			println('  ${bin}: missing')
		}
	}

	// 3. Inotify watch limit
	println('\n[inotify]')
	max_watches := (os.read_file('/proc/sys/fs/inotify/max_user_watches') or { '0' }).trim_space().int()
	println('  fs.inotify.max_user_watches: ${max_watches}')

	// 4. Models
	println('\n[models] ${home_short(cfg.models_dir)}')
	ppocr_det := os.is_file(os.join_path(cfg.models_dir, 'ppocr', 'det', 'inference.onnx'))
	ppocr_rec := os.is_file(os.join_path(cfg.models_dir, 'ppocr', 'rec', 'inference.onnx'))
	hw_rec := os.is_file(os.join_path(cfg.models_dir, 'ppocr-handwriting', 'rec', 'inference.onnx'))
	minilm_dir := os.is_dir(os.join_path(cfg.models_dir, 'embeddings', 'fastembed', 'text-minilm'))
	clip_txt_dir := os.is_dir(os.join_path(cfg.models_dir, 'embeddings', 'fastembed', 'clip-vit-b32-text'))
	clip_img_dir := os.is_dir(os.join_path(cfg.models_dir, 'embeddings', 'fastembed', 'clip-vit-b32-image'))
	println('  PP-OCR printed:      ${if ppocr_det && ppocr_rec { 'OK' } else { 'missing' }}')
	println('  PP-OCR handwriting:  ${if hw_rec { 'OK' } else { 'missing' }}')
	println('  MiniLM-L6-v2 text:   ${if minilm_dir { 'OK' } else { 'missing' }}')
	println('  CLIP ViT-B/32 text:  ${if clip_txt_dir { 'OK' } else { 'missing' }}')
	println('  CLIP ViT-B/32 image: ${if clip_img_dir { 'OK' } else { 'missing' }}')

	// 5. Stale lock check
	if os.is_file(cfg.img_lock_path) && !is_img_sync_running(cfg.img_lock_path) {
		if fix {
			os.rm(cfg.img_lock_path) or {}
			println('\n[locks] removed stale ${home_short(cfg.img_lock_path)}')
		} else {
			println('\n[locks] stale image-sync.pid detected (run with --fix to clean)')
		}
	}

	// 6. Database check
	println('\n[database]')
	if !os.is_file(cfg.db_path) {
		println('  not initialized yet (${home_short(cfg.db_path)})')
		return
	}
	mut db := store.open_db(cfg.db_path)!
	defer {
		db.close() or {}
	}
	uv := db.q_int('PRAGMA user_version;') or { 0 }
	qc := db.q_string('PRAGMA quick_check;') or { 'error' }
	files_n := sql db {
		select count from store.FileRow
	} or { 0 }
	emb_files := db.q_int('SELECT COUNT(DISTINCT path) FROM embedding_vectors') or { 0 }
	emb_chunks := sql db {
		select count from store.EmbeddingVectorRow
	} or { 0 }
	println('  path:             ${home_short(cfg.db_path)} (${format_bytes(u64(os.file_size(cfg.db_path)))})')
	println('  schema_version:   ${uv}')
	println('  quick_check:      ${qc}')
	println('  files:            ${files_n}')
	println('  embeddings:       ${emb_files} files (${emb_chunks} chunks)')
}

pub fn run_config(cfg &config.AppConfig, args []string) ! {
	if args.len == 0 || args[0] == 'show' {
		print(config.settings_to_toml(&cfg.settings))
		return
	}
	match args[0] {
		'path' {
			println(cfg.config_path)
		}
		'init' {
			s := config.default_settings()
			cfg.write_settings(&s)!
			println('Wrote default configuration to ${cfg.config_path}')
		}
		'set' {
			if args.len < 3 {
				return error('Usage: dsearch config set <key> <value>')
			}
			key := args[1]
			val := args[2]
			mut s := cfg.settings
			apply_config_set(mut s, key, val)!
			cfg.write_settings(&s)!
			println('Updated ${key} = ${val} in ${cfg.config_path}')
		}
		else {
			return error('unknown config subcommand: ${args[0]}')
		}
	}
}

fn parse_bool_val(v string) !bool {
	match v.to_lower() {
		'1', 'true', 'yes', 'on' { return true }
		'0', 'false', 'no', 'off' { return false }
		else { return error('expected boolean value, got: ${v}') }
	}
}

fn apply_config_set(mut s config.DsearchSettings, key string, val string) ! {
	match key {
		'search.default_limit' {
			s.search.default_limit = val.int()
		}
		'search.include_hidden' {
			s.search.include_hidden = parse_bool_val(val)!
		}
		'indexing.embeddings_enabled' {
			s.indexing.embeddings_enabled = parse_bool_val(val)!
		}
		'indexing.pdf.enabled' {
			s.indexing.pdf.enabled = parse_bool_val(val)!
		}
		'indexing.pdf.ocr_scanned_pages' {
			s.indexing.pdf.ocr_scanned_pages = parse_bool_val(val)!
		}
		'indexing.pdf.page_limit' {
			s.indexing.pdf.page_limit = val.int()
		}
		'indexing.notes.enabled' {
			s.indexing.notes.enabled = parse_bool_val(val)!
		}
		'indexing.notes.ocr_pages' {
			s.indexing.notes.ocr_pages = parse_bool_val(val)!
		}
		'indexing.notes.binary' {
			s.indexing.notes.binary = val
		}
		'indexing.images.enabled' {
			s.indexing.images.enabled = parse_bool_val(val)!
		}
		'indexing.images.ocr' {
			s.indexing.images.ocr = parse_bool_val(val)!
		}
		'models.inference_threads' {
			s.models.inference_threads = val.int()
		}
		'resources.pause_on_battery' {
			s.resources.pause_on_battery = parse_bool_val(val)!
		}
		'resources.max_cpu_load_per_core' {
			s.resources.max_cpu_load_per_core = val.f64()
		}
		'resources.model_idle_timeout_seconds' {
			s.resources.model_idle_timeout_seconds = val.u64()
		}
		else {
			return error('unsupported config key: ${key}')
		}
	}
}
