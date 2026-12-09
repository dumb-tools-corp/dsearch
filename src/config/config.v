module config

import os
import toml

pub const app_version = '0.2.5'

pub struct PathsConfig {
pub mut:
	state_dir  string
	models_dir string
	roots      []string
}

pub struct SearchConfig {
pub mut:
	default_limit        int = 20
	include_hidden       bool
	scan_max_depth       int = 6
	scan_max_results     int = 5000
	excluded_directories []string = ['.git', 'node_modules', '__pycache__', '.venv', 'venv',
		'target', 'build', '.cache', 'dist', '.next', '.cargo']
	excluded_extensions  []string = ['tmp', 'part', 'swp', 'lock']
}

pub struct PdfIndexingConfig {
pub mut:
	enabled           bool = true
	ocr_scanned_pages bool = true
	page_limit        int  = 2000
}

pub struct NotesIndexingConfig {
pub mut:
	enabled    bool     = true
	ocr_pages  bool     = true
	page_limit int      = 200
	binary     string   = 'scrvn2write'
	extensions []string = ['scrvn', 'xopp', 'rnote', 'svgz']
}

pub fn (n &NotesIndexingConfig) matches_extension(ext string) bool {
	low := ext.trim_left('.').to_lower()
	for e in n.extensions {
		if e.trim_left('.').to_lower() == low {
			return true
		}
	}
	return false
}

pub fn (n &NotesIndexingConfig) matches_path(path string) bool {
	ext := os.file_ext(path)
	if ext.len <= 1 {
		return false
	}
	return n.matches_extension(ext[1..])
}

pub struct DocumentIndexingConfig {
pub mut:
	enabled bool = true
	epub    bool = true
	docx    bool = true
	pptx    bool = true
	xlsx    bool = true
	odf     bool = true
}

pub fn (d &DocumentIndexingConfig) matches_extension(ext string) bool {
	if !d.enabled {
		return false
	}
	return match ext.trim_left('.').to_lower() {
		'epub' { d.epub }
		'docx' { d.docx }
		'pptx' { d.pptx }
		'xlsx' { d.xlsx }
		'odt', 'ods', 'odp', 'odg', 'odf' { d.odf }
		else { false }
	}
}

pub struct ImageIndexingConfig {
pub mut:
	enabled              bool = true
	ocr                  bool = true
	min_file_bytes       u64  = 10 * 1024
	max_file_bytes       u64  = 25 * 1024 * 1024
	min_dimension        u32  = 128
	batch_size           int  = 2
	excluded_directories []string = ['assets', 'asset', 'cursors', 'cursor', 'icons', 'icon',
		'themes', 'theme', 'sprites', 'thumbnails', '.thumbnails']
}

pub struct IndexingConfig {
pub mut:
	pdf                PdfIndexingConfig
	notes              NotesIndexingConfig
	documents          DocumentIndexingConfig
	images             ImageIndexingConfig
	embeddings_enabled bool
}

pub struct ModelsConfig {
pub mut:
	inference_threads int    = 2
	ocr_printed       string = 'ppocr'
	ocr_handwriting   string = 'ppocr-handwriting'
	ocr_formula       string = 'texo-distill-f16.gguf'
}

pub struct ResourceConfig {
pub mut:
	max_inference_threads      int  = 2
	model_idle_timeout_seconds u64  = 300
	max_workers                int  = 1
	nice_level                 int  = 19
	ionice_idle                bool = true
	pause_on_battery           bool = true
	max_cpu_load_per_core      f64  = 0.85
}

pub struct WatchConfig {
pub mut:
	debounce_ms                u64 = 350
	reconcile_interval_seconds u64 = 60
	poll_interval_ms           u64 = 150
}

pub struct DsearchSettings {
pub mut:
	paths     PathsConfig
	search    SearchConfig
	indexing  IndexingConfig
	models    ModelsConfig
	resources ResourceConfig
	watch     WatchConfig
}

@[heap]
pub struct AppConfig {
pub mut:
	config_path        string
	state_dir          string
	db_path            string
	cache_txt          string
	rev_file           string
	img_lock_path      string
	daemon_pid_path    string
	daemon_state_path  string
	models_dir         string
	search_roots       []string
	embeddings_enabled bool
	inference_threads  int
	image_batch_size   int
	pdf_page_limit     int
	settings           DsearchSettings
}

pub fn default_settings() DsearchSettings {
	home := os.getenv_opt('HOME') or { '/tmp' }
	return DsearchSettings{
		paths: PathsConfig{
			roots: ['Documents', 'Downloads', 'Pictures', 'Videos', 'Projects'].map(os.join_path(home,
				it))
		}
		search: SearchConfig{}
		indexing: IndexingConfig{}
		models: ModelsConfig{}
		resources: ResourceConfig{}
		watch: WatchConfig{}
	}
}

pub fn expand_home(path string, home string) string {
	if path == '~' {
		return home
	}
	if path.starts_with('~/') {
		return os.join_path(home, path[2..])
	}
	return path
}

fn toml_strings(doc &toml.Doc, key string, fallback []string) []string {
	val := doc.value_opt(key) or { return fallback }
	arr := val.array()
	mut out := []string{cap: arr.len}
	for item in arr {
		out << item.string()
	}
	return out
}

fn toml_string(doc &toml.Doc, key string, fallback string) string {
	val := doc.value_opt(key) or { return fallback }
	return val.string()
}

fn toml_bool(doc &toml.Doc, key string, fallback bool) bool {
	val := doc.value_opt(key) or { return fallback }
	return val.bool()
}

fn toml_int(doc &toml.Doc, key string, fallback int) int {
	val := doc.value_opt(key) or { return fallback }
	return val.int()
}

fn toml_u64(doc &toml.Doc, key string, fallback u64) u64 {
	val := doc.value_opt(key) or { return fallback }
	v := val.i64()
	if v < 0 {
		return fallback
	}
	return u64(v)
}

fn toml_f64(doc &toml.Doc, key string, fallback f64) f64 {
	val := doc.value_opt(key) or { return fallback }
	return val.f64()
}

pub fn parse_settings_toml(raw string) !DsearchSettings {
	mut s := default_settings()
	doc := toml.parse_text(raw)!

	s.paths.state_dir = toml_string(&doc, 'paths.state_dir', s.paths.state_dir)
	s.paths.models_dir = toml_string(&doc, 'paths.models_dir', s.paths.models_dir)
	s.paths.roots = toml_strings(&doc, 'paths.roots', s.paths.roots)

	s.search.default_limit = toml_int(&doc, 'search.default_limit', s.search.default_limit)
	s.search.include_hidden = toml_bool(&doc, 'search.include_hidden', s.search.include_hidden)
	s.search.scan_max_depth = toml_int(&doc, 'search.scan_max_depth', s.search.scan_max_depth)
	s.search.scan_max_results = toml_int(&doc, 'search.scan_max_results', s.search.scan_max_results)
	s.search.excluded_directories = toml_strings(&doc, 'search.excluded_directories',
		s.search.excluded_directories)
	s.search.excluded_extensions = toml_strings(&doc, 'search.excluded_extensions', s.search.excluded_extensions)

	s.indexing.embeddings_enabled = toml_bool(&doc, 'indexing.embeddings_enabled', s.indexing.embeddings_enabled)
	s.indexing.pdf.enabled = toml_bool(&doc, 'indexing.pdf.enabled', s.indexing.pdf.enabled)
	s.indexing.pdf.ocr_scanned_pages = toml_bool(&doc, 'indexing.pdf.ocr_scanned_pages',
		s.indexing.pdf.ocr_scanned_pages)
	s.indexing.pdf.page_limit = toml_int(&doc, 'indexing.pdf.page_limit', s.indexing.pdf.page_limit)

	s.indexing.notes.enabled = toml_bool(&doc, 'indexing.notes.enabled', s.indexing.notes.enabled)
	s.indexing.notes.ocr_pages = toml_bool(&doc, 'indexing.notes.ocr_pages', s.indexing.notes.ocr_pages)
	s.indexing.notes.page_limit = toml_int(&doc, 'indexing.notes.page_limit', s.indexing.notes.page_limit)
	s.indexing.notes.binary = toml_string(&doc, 'indexing.notes.binary', s.indexing.notes.binary)
	s.indexing.notes.extensions = toml_strings(&doc, 'indexing.notes.extensions', s.indexing.notes.extensions)

	s.indexing.documents.enabled = toml_bool(&doc, 'indexing.documents.enabled', s.indexing.documents.enabled)
	s.indexing.documents.epub = toml_bool(&doc, 'indexing.documents.epub', s.indexing.documents.epub)
	s.indexing.documents.docx = toml_bool(&doc, 'indexing.documents.docx', s.indexing.documents.docx)
	s.indexing.documents.pptx = toml_bool(&doc, 'indexing.documents.pptx', s.indexing.documents.pptx)
	s.indexing.documents.xlsx = toml_bool(&doc, 'indexing.documents.xlsx', s.indexing.documents.xlsx)
	s.indexing.documents.odf = toml_bool(&doc, 'indexing.documents.odf', s.indexing.documents.odf)

	s.indexing.images.enabled = toml_bool(&doc, 'indexing.images.enabled', s.indexing.images.enabled)
	s.indexing.images.ocr = toml_bool(&doc, 'indexing.images.ocr', s.indexing.images.ocr)
	s.indexing.images.min_file_bytes = toml_u64(&doc, 'indexing.images.min_file_bytes',
		s.indexing.images.min_file_bytes)
	s.indexing.images.max_file_bytes = toml_u64(&doc, 'indexing.images.max_file_bytes',
		s.indexing.images.max_file_bytes)
	s.indexing.images.min_dimension = u32(toml_int(&doc, 'indexing.images.min_dimension',
		int(s.indexing.images.min_dimension)))
	s.indexing.images.batch_size = toml_int(&doc, 'indexing.images.batch_size', s.indexing.images.batch_size)
	s.indexing.images.excluded_directories = toml_strings(&doc, 'indexing.images.excluded_directories',
		s.indexing.images.excluded_directories)

	s.models.inference_threads = toml_int(&doc, 'models.inference_threads', s.models.inference_threads)
	s.models.ocr_printed = toml_string(&doc, 'models.ocr_printed', s.models.ocr_printed)
	s.models.ocr_handwriting = toml_string(&doc, 'models.ocr_handwriting', s.models.ocr_handwriting)
	s.models.ocr_formula = toml_string(&doc, 'models.ocr_formula', s.models.ocr_formula)

	s.resources.max_inference_threads = toml_int(&doc, 'resources.max_inference_threads',
		s.resources.max_inference_threads)
	s.resources.model_idle_timeout_seconds = toml_u64(&doc, 'resources.model_idle_timeout_seconds',
		s.resources.model_idle_timeout_seconds)
	s.resources.max_workers = toml_int(&doc, 'resources.max_workers', s.resources.max_workers)
	s.resources.nice_level = toml_int(&doc, 'resources.nice_level', s.resources.nice_level)
	s.resources.ionice_idle = toml_bool(&doc, 'resources.ionice_idle', s.resources.ionice_idle)
	s.resources.pause_on_battery = toml_bool(&doc, 'resources.pause_on_battery', s.resources.pause_on_battery)
	s.resources.max_cpu_load_per_core = toml_f64(&doc, 'resources.max_cpu_load_per_core',
		s.resources.max_cpu_load_per_core)

	s.watch.debounce_ms = toml_u64(&doc, 'watch.debounce_ms', s.watch.debounce_ms)
	s.watch.reconcile_interval_seconds = toml_u64(&doc, 'watch.reconcile_interval_seconds',
		s.watch.reconcile_interval_seconds)
	s.watch.poll_interval_ms = toml_u64(&doc, 'watch.poll_interval_ms', s.watch.poll_interval_ms)

	return s
}

fn toml_quote(s string) string {
	escaped := s.replace('\\', '\\\\').replace('"', '\\"')
	return '"${escaped}"'
}

fn toml_list(items []string) string {
	if items.len == 0 {
		return '[]'
	}
	mut lines := ['[']
	for item in items {
		lines << '    ${toml_quote(item)},'
	}
	lines << ']'
	return lines.join('\n')
}

pub fn settings_to_toml(s &DsearchSettings) string {
	mut out := []string{}
	out << '[paths]'
	if s.paths.state_dir.len > 0 {
		out << 'state_dir = ${toml_quote(s.paths.state_dir)}'
	}
	if s.paths.models_dir.len > 0 {
		out << 'models_dir = ${toml_quote(s.paths.models_dir)}'
	}
	out << 'roots = ${toml_list(s.paths.roots)}'
	out << ''
	out << '[search]'
	out << 'default_limit = ${s.search.default_limit}'
	out << 'include_hidden = ${s.search.include_hidden}'
	out << 'scan_max_depth = ${s.search.scan_max_depth}'
	out << 'scan_max_results = ${s.search.scan_max_results}'
	out << 'excluded_directories = ${toml_list(s.search.excluded_directories)}'
	out << 'excluded_extensions = ${toml_list(s.search.excluded_extensions)}'
	out << ''
	out << '[indexing]'
	out << 'embeddings_enabled = ${s.indexing.embeddings_enabled}'
	out << ''
	out << '[indexing.pdf]'
	out << 'enabled = ${s.indexing.pdf.enabled}'
	out << 'ocr_scanned_pages = ${s.indexing.pdf.ocr_scanned_pages}'
	out << 'page_limit = ${s.indexing.pdf.page_limit}'
	out << ''
	out << '[indexing.notes]'
	out << 'enabled = ${s.indexing.notes.enabled}'
	out << 'ocr_pages = ${s.indexing.notes.ocr_pages}'
	out << 'page_limit = ${s.indexing.notes.page_limit}'
	out << 'binary = ${toml_quote(s.indexing.notes.binary)}'
	out << 'extensions = ${toml_list(s.indexing.notes.extensions)}'
	out << ''
	out << '[indexing.documents]'
	out << 'enabled = ${s.indexing.documents.enabled}'
	out << 'epub = ${s.indexing.documents.epub}'
	out << 'docx = ${s.indexing.documents.docx}'
	out << 'pptx = ${s.indexing.documents.pptx}'
	out << 'xlsx = ${s.indexing.documents.xlsx}'
	out << 'odf = ${s.indexing.documents.odf}'
	out << ''
	out << '[indexing.images]'
	out << 'enabled = ${s.indexing.images.enabled}'
	out << 'ocr = ${s.indexing.images.ocr}'
	out << 'min_file_bytes = ${s.indexing.images.min_file_bytes}'
	out << 'max_file_bytes = ${s.indexing.images.max_file_bytes}'
	out << 'min_dimension = ${s.indexing.images.min_dimension}'
	out << 'batch_size = ${s.indexing.images.batch_size}'
	out << 'excluded_directories = ${toml_list(s.indexing.images.excluded_directories)}'
	out << ''
	out << '[models]'
	out << 'inference_threads = ${s.models.inference_threads}'
	out << 'ocr_printed = ${toml_quote(s.models.ocr_printed)}'
	out << 'ocr_handwriting = ${toml_quote(s.models.ocr_handwriting)}'
	out << 'ocr_formula = ${toml_quote(s.models.ocr_formula)}'
	out << ''
	out << '[resources]'
	out << 'max_inference_threads = ${s.resources.max_inference_threads}'
	out << 'model_idle_timeout_seconds = ${s.resources.model_idle_timeout_seconds}'
	out << 'max_workers = ${s.resources.max_workers}'
	out << 'nice_level = ${s.resources.nice_level}'
	out << 'ionice_idle = ${s.resources.ionice_idle}'
	out << 'pause_on_battery = ${s.resources.pause_on_battery}'
	out << 'max_cpu_load_per_core = ${s.resources.max_cpu_load_per_core:.2f}'
	out << ''
	out << '[watch]'
	out << 'debounce_ms = ${s.watch.debounce_ms}'
	out << 'reconcile_interval_seconds = ${s.watch.reconcile_interval_seconds}'
	out << 'poll_interval_ms = ${s.watch.poll_interval_ms}'
	return out.join('\n') + '\n'
}

fn clamp_int(v int, lo int, hi int) int {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

fn clamp_u64(v u64, lo u64, hi u64) u64 {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

pub fn load_config() !AppConfig {
	home := os.getenv_opt('HOME') or { '/tmp' }
	config_path := os.getenv_opt('DSEARCH_CONFIG') or {
		if xdg := os.getenv_opt('XDG_CONFIG_HOME') {
			os.join_path(xdg, 'dsearch', 'config.toml')
		} else {
			os.join_path(home, '.config', 'dsearch', 'config.toml')
		}
	}

	mut settings := if os.is_file(config_path) {
		raw := os.read_file(config_path)!
		parse_settings_toml(raw)!
	} else {
		default_settings()
	}

	if v := os.getenv_opt('DSEARCH_STATE_DIR') {
		settings.paths.state_dir = v
	}
	if v := os.getenv_opt('DSEARCH_MODELS_DIR') {
		settings.paths.models_dir = v
	}
	if v := os.getenv_opt('DSEARCH_EMBEDDINGS') {
		settings.indexing.embeddings_enabled = v == '1' || v.to_lower() == 'true'
	}
	if v := os.getenv_opt('DSEARCH_INFERENCE_THREADS') {
		if v.int() > 0 {
			settings.models.inference_threads = v.int()
		}
	}
	if v := os.getenv_opt('DSEARCH_IMAGE_BATCH_SIZE') {
		if v.int() > 0 {
			settings.indexing.images.batch_size = v.int()
		}
	}
	if v := os.getenv_opt('DSEARCH_PDF_PAGE_LIMIT') {
		if v.int() > 0 {
			settings.indexing.pdf.page_limit = v.int()
		}
	}
	if v := os.getenv_opt('DSEARCH_PAUSE_ON_BATTERY') {
		settings.resources.pause_on_battery = v == '1' || v.to_lower() == 'true'
	}

	settings.resources.model_idle_timeout_seconds = clamp_u64(settings.resources.model_idle_timeout_seconds,
		0, 86_400)
	settings.resources.max_workers = clamp_int(settings.resources.max_workers, 1, 8)
	settings.resources.nice_level = clamp_int(settings.resources.nice_level, 0, 19)
	if settings.resources.max_cpu_load_per_core < 0.0 {
		settings.resources.max_cpu_load_per_core = 0.0
	} else if settings.resources.max_cpu_load_per_core > 10.0 {
		settings.resources.max_cpu_load_per_core = 10.0
	}
	max_t := clamp_int(settings.resources.max_inference_threads, 1, 8)
	settings.models.inference_threads = clamp_int(settings.models.inference_threads, 1, max_t)
	settings.indexing.pdf.page_limit = clamp_int(settings.indexing.pdf.page_limit, 1, 5000)
	settings.indexing.notes.page_limit = clamp_int(settings.indexing.notes.page_limit, 1, 2000)
	if settings.indexing.notes.binary.trim_space().len == 0 {
		settings.indexing.notes.binary = 'scrvn2write'
	} else {
		settings.indexing.notes.binary = expand_home(settings.indexing.notes.binary.trim_space(),
			home)
	}
	settings.indexing.images.batch_size = clamp_int(settings.indexing.images.batch_size, 1, 4)
	if settings.indexing.images.min_file_bytes < 1 {
		settings.indexing.images.min_file_bytes = 1
	}
	if settings.indexing.images.max_file_bytes < settings.indexing.images.min_file_bytes {
		settings.indexing.images.max_file_bytes = settings.indexing.images.min_file_bytes
	}
	settings.watch.debounce_ms = clamp_u64(settings.watch.debounce_ms, 50, 5000)
	settings.watch.reconcile_interval_seconds = clamp_u64(settings.watch.reconcile_interval_seconds,
		5, 3600)
	settings.watch.poll_interval_ms = clamp_u64(settings.watch.poll_interval_ms, 25, 2000)
	settings.search.default_limit = clamp_int(settings.search.default_limit, 1, 100)
	settings.search.scan_max_depth = clamp_int(settings.search.scan_max_depth, 1, 32)
	settings.search.scan_max_results = clamp_int(settings.search.scan_max_results, 1, 100_000)

	mut search_roots := []string{cap: settings.paths.roots.len}
	for r in settings.paths.roots {
		search_roots << expand_home(r, home)
	}
	state_dir := if settings.paths.state_dir.len > 0 {
		expand_home(settings.paths.state_dir, home)
	} else if xdg := os.getenv_opt('XDG_STATE_HOME') {
		os.join_path(xdg, 'dsearch')
	} else {
		os.join_path(home, '.local', 'state', 'dsearch')
	}
	models_dir := if settings.paths.models_dir.len > 0 {
		expand_home(settings.paths.models_dir, home)
	} else if xdg := os.getenv_opt('XDG_DATA_HOME') {
		os.join_path(xdg, 'dsearch', 'models')
	} else {
		os.join_path(home, '.local', 'share', 'dsearch', 'models')
	}

	return AppConfig{
		config_path: config_path
		state_dir: state_dir
		db_path: os.join_path(state_dir, 'content-index.db')
		cache_txt: os.join_path(state_dir, 'file-index.txt')
		rev_file: os.join_path(state_dir, 'index.rev')
		img_lock_path: os.join_path(state_dir, 'image-sync.pid')
		daemon_pid_path: os.join_path(state_dir, 'daemon.pid')
		daemon_state_path: os.join_path(state_dir, 'daemon-state.json')
		models_dir: models_dir
		search_roots: search_roots
		embeddings_enabled: settings.indexing.embeddings_enabled
		inference_threads: settings.models.inference_threads
		image_batch_size: settings.indexing.images.batch_size
		pdf_page_limit: settings.indexing.pdf.page_limit
		settings: settings
	}
}

pub fn (cfg &AppConfig) write_settings(s &DsearchSettings) ! {
	parent := os.dir(cfg.config_path)
	if parent.len > 0 {
		os.mkdir_all(parent)!
	}
	os.write_file(cfg.config_path, settings_to_toml(s))!
}

pub fn resolve_executable(bin string) ?string {
	trimmed := bin.trim_space()
	if trimmed.len == 0 {
		return none
	}
	if trimmed.contains('/') {
		if os.is_executable(trimmed) && os.is_file(trimmed) {
			return trimmed
		}
		return none
	}
	if found := os.find_abs_path_of_executable(trimmed) {
		return found
	}
	if home := os.getenv_opt('HOME') {
		local_bin := os.join_path(home, '.local', 'bin', trimmed)
		if os.is_executable(local_bin) && os.is_file(local_bin) {
			return local_bin
		}
	}
	return none
}

pub fn (cfg &AppConfig) ensure_required_dependencies() ! {
	mut missing := []string{}
	if cfg.settings.indexing.notes.enabled {
		if resolve_executable(cfg.settings.indexing.notes.binary) == none {
			missing << 'scrvn2write (${cfg.settings.indexing.notes.binary}) not found'
		}
	}
	if cfg.settings.indexing.pdf.enabled {
		for bin in ['pdfinfo', 'pdftotext', 'pdftoppm'] {
			if resolve_executable(bin) == none {
				missing << 'Poppler binary missing: ${bin}'
			}
		}
	}
	if missing.len > 0 {
		return error('Missing required dependencies:\n- ${missing.join('\n- ')}')
	}
}
