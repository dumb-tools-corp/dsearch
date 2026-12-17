module config

import os

pub const app_version = '0.2.9'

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
	scan_max_depth       int      = 6
	scan_max_results     int      = 50_000
	excluded_directories []string = ['.git', 'node_modules', '__pycache__', '.venv', 'venv', 'target',
		'build', '.cache', 'dist', '.next', '.cargo', 'translations', 'locales', 'locale', 'i18n']
	excluded_extensions  []string = ['tmp', 'part', 'swp', 'lock',
		// C / C++ / Objective-C / CUDA
		'c', 'h', 'cc', 'cpp', 'cxx', 'hh', 'hpp', 'hxx', 'ipp', 'inl', 'm', 'mm', 'cu', 'cuh',
		// Systems & compiled languages
		'rs', 'go', 'v', 'vv', 'vsh', 'zig', 'nim', 'odin', 'd', 'cr', 'ada', 'adb', 'ads', 'f',
		'f90', 'f95', 'for', 'pas', 'asm', 's',
		// JVM / .NET / Mobile
		'java', 'kt', 'kts', 'scala', 'groovy', 'gradle', 'cs', 'csx', 'vb', 'fs', 'fsi', 'fsx',
		'swift', 'dart',
		// JavaScript / TypeScript / Web frontend
		'js', 'jsx', 'mjs', 'cjs', 'ts', 'tsx', 'mts', 'cts', 'vue', 'svelte', 'astro', 'css',
		'scss', 'sass', 'less', 'styl',
		// Scripting & dynamic languages
		'py', 'pyi', 'pyw', 'pyx', 'pxd', 'rb', 'erb', 'rake', 'pl', 'pm', 'php', 'phtml', 'lua',
		'r', 'jl',
		// Functional / BEAM / Lisp
		'ex', 'exs', 'erl', 'hrl', 'clj', 'cljs', 'cljc', 'edn', 'hs', 'lhs', 'ml', 'mli', 'lisp',
		'lsp', 'scm', 'rkt', 'el',
		// Shell & CLI scripts
		'sh', 'bash', 'zsh', 'fish', 'ksh', 'csh', 'ps1', 'psm1', 'psd1', 'bat', 'cmd', 'awk',
		'sed',
		// Query, shaders, build, IDL, IaC, HDL & misc code
		'sql', 'nix', 'cmake', 'mk', 'gn', 'gni', 'ninja', 'bzl', 'glsl', 'hlsl', 'wgsl', 'vert',
		'frag', 'comp', 'proto', 'graphql', 'gql', 'tf', 'tfvars', 'hcl', 'qml', 'gd', 'sol',
		'vhd', 'vhdl', 'sv']
}

pub struct PdfIndexingConfig {
pub mut:
	enabled           bool = true
	ocr_scanned_pages bool = true
	page_limit        int  = 2000
	max_chars         int  = 2_500_000
}

pub struct NotesIndexingConfig {
pub mut:
	enabled    bool     = true
	ocr_pages  bool     = true
	page_limit int      = 200
	binary     string   = 'rawstroke'
	extensions []string = ['scrvn', 'xopp', 'rnote', 'svgz', 'excalidraw']
}

pub fn (n &NotesIndexingConfig) matches_extension(ext string) bool {
	low := ext.trim_left('.').to_lower()
	return n.extensions.any(it.trim_left('.').to_lower() == low)
}

pub fn (n &NotesIndexingConfig) matches_path(path string) bool {
	ext := os.file_ext(path)
	return ext.len > 1 && n.matches_extension(ext[1..])
}

pub struct DocumentIndexingConfig {
pub mut:
	enabled       bool = true
	epub          bool = true
	docx          bool = true
	pptx          bool = true
	xlsx          bool = true
	odf           bool = true
	zim           bool = true
	pim           bool = true
	zim_max_pages int  = 2000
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
		'zim' { d.zim }
		else { false }
	}
}

pub struct ImageIndexingConfig {
pub mut:
	enabled              bool     = true
	ocr                  bool     = true
	clip_tags            bool     = true
	caption              bool
	min_file_bytes       u64      = 10 * 1024
	max_file_bytes       u64      = 25 * 1024 * 1024
	min_dimension        u32      = 128
	excluded_directories []string = ['assets', 'asset', 'cursors', 'cursor', 'icons', 'icon', 'themes',
		'theme', 'sprites', 'thumbnails', '.thumbnails']
}

pub struct IndexingConfig {
pub mut:
	pdf                PdfIndexingConfig
	notes              NotesIndexingConfig
	documents          DocumentIndexingConfig
	images             ImageIndexingConfig
	embeddings_enabled bool = true
	max_text_chars     int  = 2_500_000
}

pub struct ModelsConfig {
pub mut:
	inference_threads int    = 4
	ocr_printed       string = 'ppocr'
	ocr_handwriting   string = 'ppocr-handwriting'
}

pub struct ResourceConfig {
pub mut:
	max_inference_threads int  = 6
	nice_level            int  = 19
	ionice_idle           bool = true
	pause_on_battery      bool = true
	max_cpu_load_per_core f64  = 0.85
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
	config_path       string
	state_dir         string
	db_path           string
	cache_txt         string
	rev_file          string
	daemon_pid_path   string
	daemon_state_path string
	query_sock_path   string
	models_dir        string
	search_roots      []string
	settings          DsearchSettings
}

pub fn default_settings() DsearchSettings {
	home := os.getenv_opt('HOME') or { '/tmp' }
	return DsearchSettings{
		paths: PathsConfig{
			roots: ['Documents', 'Downloads', 'Pictures', 'Videos', 'Projects'].map(os.join_path(home,
				it))
		}
	}
}

pub fn expand_home(path string, home string) string {
	if path == '~' {
		return home
	}
	return if path.starts_with('~/') { os.join_path(home, path[2..]) } else { path }
}

fn clamp[T](v T, lo T, hi T) T {
	return if v < lo { lo } else if v > hi { hi } else { v }
}

pub fn load_config() !AppConfig {
	home := os.getenv_opt('HOME') or { '/tmp' }
	config_path := os.getenv_opt('DSEARCH_CONFIG') or {
		base := os.getenv_opt('XDG_CONFIG_HOME') or { os.join_path(home, '.config') }
		os.join_path(base, 'dsearch', 'config.toml')
	}
	mut s := if os.is_file(config_path) {
		parse_settings_toml(os.read_file(config_path)!)!
	} else {
		default_settings()
	}

	if v := os.getenv_opt('DSEARCH_STATE_DIR') {
		s.paths.state_dir = v
	}
	if v := os.getenv_opt('DSEARCH_MODELS_DIR') {
		s.paths.models_dir = v
	}
	if v := os.getenv_opt('DSEARCH_EMBEDDINGS') {
		s.indexing.embeddings_enabled = v == '1' || v.to_lower() == 'true'
	}
	if v := os.getenv_opt('DSEARCH_INFERENCE_THREADS') {
		if v.int() > 0 {
			s.models.inference_threads = v.int()
		}
	}
	if v := os.getenv_opt('DSEARCH_PDF_PAGE_LIMIT') {
		if v.int() > 0 {
			s.indexing.pdf.page_limit = v.int()
		}
	}
	if v := os.getenv_opt('DSEARCH_PDF_MAX_CHARS') {
		if v.int() > 0 {
			s.indexing.pdf.max_chars = v.int()
		}
	}
	if v := os.getenv_opt('DSEARCH_MAX_TEXT_CHARS') {
		if v.int() > 0 {
			s.indexing.max_text_chars = v.int()
		}
	}
	if v := os.getenv_opt('DSEARCH_PAUSE_ON_BATTERY') {
		s.resources.pause_on_battery = v == '1' || v.to_lower() == 'true'
	}

	s.resources.nice_level = clamp(s.resources.nice_level, 0, 19)
	s.resources.max_cpu_load_per_core = clamp(s.resources.max_cpu_load_per_core, 0.0, 10.0)
	max_t := clamp(s.resources.max_inference_threads, 1, 8)
	s.models.inference_threads = clamp(s.models.inference_threads, 1, max_t)
	s.indexing.pdf.page_limit = clamp(s.indexing.pdf.page_limit, 1, 5000)
	s.indexing.pdf.max_chars = clamp(s.indexing.pdf.max_chars, 10_000, 50_000_000)
	s.indexing.max_text_chars = clamp(s.indexing.max_text_chars, 10_000, 50_000_000)
	s.indexing.notes.page_limit = clamp(s.indexing.notes.page_limit, 1, 2000)
	s.indexing.documents.zim_max_pages = clamp(s.indexing.documents.zim_max_pages, 10, 20_000)
	trimmed_bin := s.indexing.notes.binary.trim_space()
	s.indexing.notes.binary = if trimmed_bin.len == 0 { 'rawstroke' } else { expand_home(trimmed_bin, home) }
	if s.indexing.notes.binary == 'scrvn2write' && resolve_executable('scrvn2write') == none
		&& resolve_executable('rawstroke') != none {
		s.indexing.notes.binary = 'rawstroke'
	}
	if s.indexing.images.min_file_bytes < 1 {
		s.indexing.images.min_file_bytes = 1
	}
	if s.indexing.images.max_file_bytes < s.indexing.images.min_file_bytes {
		s.indexing.images.max_file_bytes = s.indexing.images.min_file_bytes
	}
	s.watch.debounce_ms = clamp(s.watch.debounce_ms, u64(50), u64(5000))
	s.watch.reconcile_interval_seconds = clamp(s.watch.reconcile_interval_seconds, u64(5), u64(3600))
	s.watch.poll_interval_ms = clamp(s.watch.poll_interval_ms, u64(25), u64(2000))
	s.search.default_limit = clamp(s.search.default_limit, 1, 100)
	s.search.scan_max_depth = clamp(s.search.scan_max_depth, 1, 32)
	s.search.scan_max_results = clamp(s.search.scan_max_results, 1, 500_000)

	state_dir := if s.paths.state_dir.len > 0 {
		expand_home(s.paths.state_dir, home)
	} else {
		os.join_path(os.getenv_opt('XDG_STATE_HOME') or { os.join_path(home, '.local', 'state') },
			'dsearch')
	}
	models_dir := if s.paths.models_dir.len > 0 {
		expand_home(s.paths.models_dir, home)
	} else {
		os.join_path(os.getenv_opt('XDG_DATA_HOME') or { os.join_path(home, '.local', 'share') },
			'dsearch', 'models')
	}

	return AppConfig{
		config_path:       config_path
		state_dir:         state_dir
		db_path:           os.join_path(state_dir, 'content-index.db')
		cache_txt:         os.join_path(state_dir, 'file-index.txt')
		rev_file:          os.join_path(state_dir, 'index.rev')
		daemon_pid_path:   os.join_path(state_dir, 'daemon.pid')
		daemon_state_path: os.join_path(state_dir, 'daemon-state.json')
		query_sock_path:   os.join_path(state_dir, 'query.sock')
		models_dir:        models_dir
		search_roots:      s.paths.roots.map(expand_home(it, home))
		settings:          s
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
		return if os.is_executable(trimmed) && os.is_file(trimmed) { trimmed } else { none }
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

pub fn (cfg &AppConfig) ensure_required_dependencies(pdfium_ok bool) ! {
	mut missing := []string{}
	if cfg.settings.indexing.notes.enabled && resolve_executable(cfg.settings.indexing.notes.binary) == none {
		missing << 'rawstroke (${cfg.settings.indexing.notes.binary}) not found'
	}
	if cfg.settings.indexing.pdf.enabled && !pdfium_ok {
		for bin in ['pdfinfo', 'pdftotext', 'pdftoppm'] {
			if resolve_executable(bin) == none {
				missing << 'Poppler binary missing: ${bin} (install Poppler or fetch PDFium via `make fetch-deps`)'
			}
		}
	}
	if missing.len > 0 {
		return error('Missing required dependencies:\n- ${missing.join('\n- ')}')
	}
}
