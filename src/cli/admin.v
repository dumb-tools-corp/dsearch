module cli

import json2
import os
import app
import config
import fs
import ml
import store

struct StatusReportJson {
	version        string
	daemon_running bool
	daemon_healthy bool
	daemon_pid     int
	uptime_seconds u64
	last_heartbeat u64
	paused         bool
	pause_reason   ?string
	on_battery     bool
	load_per_core  f64
	indexed_files  int
	active_workers int
	embed_pending  int
	pdf_queued     int
	pdf_processing int
	ocr_queued     int
	ocr_processing int
	ocr_failed     int
}

pub fn run_status(cfg &config.AppConfig, args []string) ! {
	daemon_pid := (os.read_file(cfg.daemon_pid_path) or { '' }).trim_space().int()
	daemon_alive := app.is_pid_alive(daemon_pid)
	now_sec := app.unix_now()
	mut last_hb, mut uptime, mut active_workers := u64(0), u64(0), 0
	if st := app.read_daemon_state(cfg.daemon_state_path) {
		last_hb, active_workers = st.last_heartbeat, st.active_workers
		if daemon_alive && now_sec >= st.started_at && st.started_at > 0 {
			uptime = now_sec - st.started_at
		}
	}
	healthy := daemon_alive && (last_hb == 0 || (now_sec >= last_hb && now_sec - last_hb <= 60))
	guard := app.evaluate_heavy_ml_pause(&cfg.settings.resources, cfg.state_dir)

	mut indexed_files, mut pdf_pages, mut embeddings, mut embed_chunks, mut embed_pending, mut images := 0, 0, 0, 0, 0, 0
	mut jobs := map[string]int{}
	mut db_bytes := u64(0)

	if os.is_file(cfg.db_path) {
		db_bytes = u64(os.file_size(cfg.db_path))
		mut db := store.open_db(cfg.db_path)!
		defer {
			db.close() or {}
		}
		indexed_files = db.q_int('SELECT COUNT(*) FROM files') or { 0 }
		pdf_pages = db.q_int('SELECT COUNT(*) FROM pdf_pages') or { 0 }
		embeddings = db.q_int('SELECT COUNT(DISTINCT path) FROM embedding_vectors') or { 0 }
		embed_chunks = db.q_int('SELECT COUNT(*) FROM embedding_vectors') or { 0 }
		embed_pending = db.q_int("SELECT COUNT(*) FROM files f
			LEFT JOIN (SELECT DISTINCT path FROM embedding_vectors WHERE model_id = '${ml.text_model_id}' AND modality = 'text') ev
			ON ev.path = f.path WHERE f.has_body = 1 AND ev.path IS NULL") or { 0 }
		images = db.q_int('SELECT COUNT(*) FROM image_cache') or { 0 }
		for row in db.exec('SELECT task, status, COUNT(*) FROM model_jobs GROUP BY task, status') or { [] } {
			if row.vals.len >= 3 {
				jobs['${row.vals[0]}:${row.vals[1]}'] = row.vals[2].int()
			}
		}
	}

	pdf_queued, pdf_processing := jobs['pdf_pages:queued'], jobs['pdf_pages:processing']
	ocr_queued, ocr_processing, ocr_failed := jobs['image_ocr:queued'], jobs['image_ocr:processing'], jobs['image_ocr:failed']
	queued_jobs := pdf_queued + pdf_processing + ocr_queued + ocr_processing
	failed_jobs := jobs['pdf_pages:failed'] + ocr_failed

	if '--json' in args {
		println(json2.encode(StatusReportJson{
			version: config.app_version, daemon_running: daemon_alive, daemon_healthy: healthy,
			daemon_pid: daemon_pid, uptime_seconds: uptime, last_heartbeat: last_hb,
			paused: guard.paused, pause_reason: if guard.reason.len > 0 { guard.reason } else { none },
			on_battery: guard.on_battery, load_per_core: guard.load_per_core,
			indexed_files: indexed_files, active_workers: active_workers, embed_pending: embed_pending,
			pdf_queued: pdf_queued, pdf_processing: pdf_processing, ocr_queued: ocr_queued,
			ocr_processing: ocr_processing, ocr_failed: ocr_failed
		}, prettify: true))
		return
	}

	println('dsearch ${config.app_version}')
	println('  Daemon:        ${if daemon_alive { 'running (pid ${daemon_pid})' } else { 'stopped' }}')
	println('  Heavy ML:      ${if guard.paused { 'paused (${guard.reason})' } else { 'active' }} (battery=${guard.on_battery}, load/core=${guard.load_per_core:.2f})')
	println('  Indexed files: ${indexed_files} (${pdf_pages} PDF/note/ZIM pages, ${images} cached images)')
	println('  Embeddings:    ${embeddings} files / ${embed_chunks} chunks (${embed_pending} text docs pending)')
	println('  Model jobs:    ${queued_jobs} queued, ${failed_jobs} failed')
	println('  Database:      ${home_short(cfg.db_path)} (${format_bytes(db_bytes)})')
}

pub fn run_doctor(cfg &config.AppConfig, _ []string) ! {
	println('dsearch ${config.app_version} doctor\n')
	println('[config] ${home_short(cfg.config_path)} (${if os.is_file(cfg.config_path) { 'found' } else { 'defaults' }})')
	for r in cfg.search_roots {
		println('  root ${home_short(r)}: ${if os.is_dir(r) { 'OK' } else { 'MISSING' }}')
	}
	println('\n[tools]')
	println('  PDFium (in-process): ${if fs.pdfium_available() { 'OK (active, zero Poppler subprocesses)' } else { 'not found (using Poppler fallback)' }}')
	for bin in ['pdfinfo', 'pdftotext', 'pdftoppm', 'pdfimages', cfg.settings.indexing.notes.binary,
		'wl-copy', 'cliphist'] {
		if found := config.resolve_executable(bin) {
			println('  ${bin}: OK (${found})')
		} else {
			println('  ${bin}: missing')
		}
	}
	max_watches := (os.read_file('/proc/sys/fs/inotify/max_user_watches') or { '0' }).trim_space().int()
	println('\n[inotify]\n  fs.inotify.max_user_watches: ${max_watches}')

	println('\n[models] ${home_short(cfg.models_dir)}')
	check := fn (ok bool) string {
		return if ok { 'OK' } else { 'missing' }
	}
	println('  PP-OCR printed:      ${check(os.is_file(os.join_path(cfg.models_dir, 'ppocr', 'det', 'inference.onnx')) && os.is_file(os.join_path(cfg.models_dir, 'ppocr', 'rec', 'inference.onnx')))}')
	println('  PP-OCR handwriting:  ${check(os.is_file(os.join_path(cfg.models_dir, 'ppocr-handwriting', 'rec', 'inference.onnx')))}')
	println('  MiniLM-L6-v2 text:   ${check(os.is_dir(os.join_path(cfg.models_dir, 'embeddings', 'fastembed', 'text-minilm')))}')
	println('  CLIP ViT-B/32 text:  ${check(os.is_dir(os.join_path(cfg.models_dir, 'embeddings', 'fastembed', 'clip-vit-b32-text')))}')
	println('  CLIP ViT-B/32 image: ${check(os.is_dir(os.join_path(cfg.models_dir, 'embeddings', 'fastembed', 'clip-vit-b32-image')))}')
	println('  Captioner (optional):${check(os.is_dir(os.join_path(cfg.models_dir, 'caption')))}')

	println('\n[database]')
	if !os.is_file(cfg.db_path) {
		println('  not initialized yet (${home_short(cfg.db_path)})')
		return
	}
	mut db := store.open_db(cfg.db_path)!
	defer {
		db.close() or {}
	}
	println('  path:           ${home_short(cfg.db_path)} (${format_bytes(u64(os.file_size(cfg.db_path)))})')
	println('  schema_version: ${db.q_int('PRAGMA user_version;') or { 0 }}')
	println('  quick_check:    ${db.q_string('PRAGMA quick_check;') or { 'error' }}')
	println('  files:          ${db.q_int('SELECT COUNT(*) FROM files') or { 0 }}')
	println('  embeddings:     ${db.q_int('SELECT COUNT(DISTINCT path) FROM embedding_vectors') or { 0 }} files (${db.q_int('SELECT COUNT(*) FROM embedding_vectors') or { 0 }} chunks)')
}

pub fn run_config(cfg &config.AppConfig, args []string) ! {
	if args.len == 0 || args[0] == 'show' {
		print(config.settings_to_toml(&cfg.settings))
		return
	}
	if args[0] in ['-h', '--help', 'help'] {
		println('Usage: dsearch config <show | path | init | set <key> <value>>')
		return
	}
	match args[0] {
		'path' { println(cfg.config_path) }
		'init' {
			s := config.default_settings()
			cfg.write_settings(&s)!
			println('Wrote default configuration to ${cfg.config_path}')
		}
		'set' {
			if args.len < 3 {
				return error('Usage: dsearch config set <key> <value>')
			}
			mut s := cfg.settings
			apply_config_set(mut s, args[1], args[2])!
			cfg.write_settings(&s)!
			println('Updated ${args[1]} = ${args[2]} in ${cfg.config_path}')
		}
		else { return error('unknown config subcommand: ${args[0]}') }
	}
}

fn parse_bool_val(v string) !bool {
	return match v.to_lower() {
		'1', 'true', 'yes', 'on' { true }
		'0', 'false', 'no', 'off' { false }
		else { return error('expected boolean value, got: ${v}') }
	}
}

fn apply_config_set(mut s config.DsearchSettings, key string, val string) ! {
	match key {
		'search.default_limit' { s.search.default_limit = val.int() }
		'search.include_hidden' { s.search.include_hidden = parse_bool_val(val)! }
		'indexing.embeddings_enabled' { s.indexing.embeddings_enabled = parse_bool_val(val)! }
		'indexing.pdf.enabled' { s.indexing.pdf.enabled = parse_bool_val(val)! }
		'indexing.pdf.ocr_scanned_pages' { s.indexing.pdf.ocr_scanned_pages = parse_bool_val(val)! }
		'indexing.pdf.page_limit' { s.indexing.pdf.page_limit = val.int() }
		'indexing.notes.enabled' { s.indexing.notes.enabled = parse_bool_val(val)! }
		'indexing.notes.ocr_pages' { s.indexing.notes.ocr_pages = parse_bool_val(val)! }
		'indexing.notes.binary' { s.indexing.notes.binary = val }
		'indexing.documents.zim' { s.indexing.documents.zim = parse_bool_val(val)! }
		'indexing.images.enabled' { s.indexing.images.enabled = parse_bool_val(val)! }
		'indexing.images.ocr' { s.indexing.images.ocr = parse_bool_val(val)! }
		'indexing.images.clip_tags' { s.indexing.images.clip_tags = parse_bool_val(val)! }
		'indexing.images.caption' { s.indexing.images.caption = parse_bool_val(val)! }
		'models.inference_threads' { s.models.inference_threads = val.int() }
		'resources.pause_on_battery' { s.resources.pause_on_battery = parse_bool_val(val)! }
		'resources.max_cpu_load_per_core' { s.resources.max_cpu_load_per_core = val.f64() }
		else { return error('unsupported config key: ${key}') }
	}
}
