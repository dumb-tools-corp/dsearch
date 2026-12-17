module config

import toml

fn toml_strings(doc &toml.Doc, key string, fb []string) []string {
	val := doc.value_opt(key) or { return fb }
	return val.array().map(it.string())
}

fn toml_str(doc &toml.Doc, key string, fb string) string {
	return (doc.value_opt(key) or { return fb }).string()
}

fn toml_bool(doc &toml.Doc, key string, fb bool) bool {
	return (doc.value_opt(key) or { return fb }).bool()
}

fn toml_int(doc &toml.Doc, key string, fb int) int {
	return (doc.value_opt(key) or { return fb }).int()
}

fn toml_u64(doc &toml.Doc, key string, fb u64) u64 {
	v := (doc.value_opt(key) or { return fb }).i64()
	return if v < 0 { fb } else { u64(v) }
}

fn toml_f64(doc &toml.Doc, key string, fb f64) f64 {
	return (doc.value_opt(key) or { return fb }).f64()
}

pub fn parse_settings_toml(raw string) !DsearchSettings {
	mut s := default_settings()
	doc := toml.parse_text(raw)!

	s.paths.state_dir = toml_str(&doc, 'paths.state_dir', s.paths.state_dir)
	s.paths.models_dir = toml_str(&doc, 'paths.models_dir', s.paths.models_dir)
	s.paths.roots = toml_strings(&doc, 'paths.roots', s.paths.roots)

	s.search.default_limit = toml_int(&doc, 'search.default_limit', s.search.default_limit)
	s.search.include_hidden = toml_bool(&doc, 'search.include_hidden', s.search.include_hidden)
	s.search.scan_max_depth = toml_int(&doc, 'search.scan_max_depth', s.search.scan_max_depth)
	s.search.scan_max_results = toml_int(&doc, 'search.scan_max_results', s.search.scan_max_results)
	s.search.excluded_directories = toml_strings(&doc, 'search.excluded_directories',
		s.search.excluded_directories)
	s.search.excluded_extensions = toml_strings(&doc, 'search.excluded_extensions', s.search.excluded_extensions)

	s.indexing.embeddings_enabled = toml_bool(&doc, 'indexing.embeddings_enabled', s.indexing.embeddings_enabled)
	s.indexing.max_text_chars = toml_int(&doc, 'indexing.max_text_chars', s.indexing.max_text_chars)
	s.indexing.pdf.enabled = toml_bool(&doc, 'indexing.pdf.enabled', s.indexing.pdf.enabled)
	s.indexing.pdf.ocr_scanned_pages = toml_bool(&doc, 'indexing.pdf.ocr_scanned_pages',
		s.indexing.pdf.ocr_scanned_pages)
	s.indexing.pdf.page_limit = toml_int(&doc, 'indexing.pdf.page_limit', s.indexing.pdf.page_limit)
	s.indexing.pdf.max_chars = toml_int(&doc, 'indexing.pdf.max_chars', s.indexing.pdf.max_chars)

	s.indexing.notes.enabled = toml_bool(&doc, 'indexing.notes.enabled', s.indexing.notes.enabled)
	s.indexing.notes.ocr_pages = toml_bool(&doc, 'indexing.notes.ocr_pages', s.indexing.notes.ocr_pages)
	s.indexing.notes.page_limit = toml_int(&doc, 'indexing.notes.page_limit', s.indexing.notes.page_limit)
	s.indexing.notes.binary = toml_str(&doc, 'indexing.notes.binary', s.indexing.notes.binary)
	s.indexing.notes.extensions = toml_strings(&doc, 'indexing.notes.extensions', s.indexing.notes.extensions)

	s.indexing.documents.enabled = toml_bool(&doc, 'indexing.documents.enabled', s.indexing.documents.enabled)
	s.indexing.documents.epub = toml_bool(&doc, 'indexing.documents.epub', s.indexing.documents.epub)
	s.indexing.documents.docx = toml_bool(&doc, 'indexing.documents.docx', s.indexing.documents.docx)
	s.indexing.documents.pptx = toml_bool(&doc, 'indexing.documents.pptx', s.indexing.documents.pptx)
	s.indexing.documents.xlsx = toml_bool(&doc, 'indexing.documents.xlsx', s.indexing.documents.xlsx)
	s.indexing.documents.odf = toml_bool(&doc, 'indexing.documents.odf', s.indexing.documents.odf)
	s.indexing.documents.zim = toml_bool(&doc, 'indexing.documents.zim', s.indexing.documents.zim)
	s.indexing.documents.pim = toml_bool(&doc, 'indexing.documents.pim', s.indexing.documents.pim)
	s.indexing.documents.zim_max_pages = toml_int(&doc, 'indexing.documents.zim_max_pages',
		s.indexing.documents.zim_max_pages)

	s.indexing.images.enabled = toml_bool(&doc, 'indexing.images.enabled', s.indexing.images.enabled)
	s.indexing.images.ocr = toml_bool(&doc, 'indexing.images.ocr', s.indexing.images.ocr)
	s.indexing.images.clip_tags = toml_bool(&doc, 'indexing.images.clip_tags', s.indexing.images.clip_tags)
	s.indexing.images.caption = toml_bool(&doc, 'indexing.images.caption', s.indexing.images.caption)
	s.indexing.images.min_file_bytes = toml_u64(&doc, 'indexing.images.min_file_bytes',
		s.indexing.images.min_file_bytes)
	s.indexing.images.max_file_bytes = toml_u64(&doc, 'indexing.images.max_file_bytes',
		s.indexing.images.max_file_bytes)
	s.indexing.images.min_dimension = u32(toml_int(&doc, 'indexing.images.min_dimension',
		int(s.indexing.images.min_dimension)))
	s.indexing.images.excluded_directories = toml_strings(&doc, 'indexing.images.excluded_directories',
		s.indexing.images.excluded_directories)

	s.models.inference_threads = toml_int(&doc, 'models.inference_threads', s.models.inference_threads)
	s.models.ocr_printed = toml_str(&doc, 'models.ocr_printed', s.models.ocr_printed)
	s.models.ocr_handwriting = toml_str(&doc, 'models.ocr_handwriting', s.models.ocr_handwriting)

	s.resources.max_inference_threads = toml_int(&doc, 'resources.max_inference_threads',
		s.resources.max_inference_threads)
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
	return '"' + s.replace('\\', '\\\\').replace('"', '\\"') + '"'
}

fn toml_list(items []string) string {
	if items.len == 0 {
		return '[]'
	}
	return '[\n' + items.map('    ${toml_quote(it)},').join('\n') + '\n]'
}

pub fn settings_to_toml(s &DsearchSettings) string {
	mut out := ['[paths]']
	if s.paths.state_dir.len > 0 {
		out << 'state_dir = ${toml_quote(s.paths.state_dir)}'
	}
	if s.paths.models_dir.len > 0 {
		out << 'models_dir = ${toml_quote(s.paths.models_dir)}'
	}
	out << 'roots = ${toml_list(s.paths.roots)}'
	out << '\n[search]'
	out << 'default_limit = ${s.search.default_limit}'
	out << 'include_hidden = ${s.search.include_hidden}'
	out << 'scan_max_depth = ${s.search.scan_max_depth}'
	out << 'scan_max_results = ${s.search.scan_max_results}'
	out << 'excluded_directories = ${toml_list(s.search.excluded_directories)}'
	out << 'excluded_extensions = ${toml_list(s.search.excluded_extensions)}'
	out << '\n[indexing]\nembeddings_enabled = ${s.indexing.embeddings_enabled}\nmax_text_chars = ${s.indexing.max_text_chars}'
	out << '\n[indexing.pdf]\nenabled = ${s.indexing.pdf.enabled}\nocr_scanned_pages = ${s.indexing.pdf.ocr_scanned_pages}\npage_limit = ${s.indexing.pdf.page_limit}\nmax_chars = ${s.indexing.pdf.max_chars}'
	out << '\n[indexing.notes]\nenabled = ${s.indexing.notes.enabled}\nocr_pages = ${s.indexing.notes.ocr_pages}\npage_limit = ${s.indexing.notes.page_limit}\nbinary = ${toml_quote(s.indexing.notes.binary)}\nextensions = ${toml_list(s.indexing.notes.extensions)}'
	out << '\n[indexing.documents]\nenabled = ${s.indexing.documents.enabled}\nepub = ${s.indexing.documents.epub}\ndocx = ${s.indexing.documents.docx}\npptx = ${s.indexing.documents.pptx}\nxlsx = ${s.indexing.documents.xlsx}\nodf = ${s.indexing.documents.odf}\nzim = ${s.indexing.documents.zim}\npim = ${s.indexing.documents.pim}\nzim_max_pages = ${s.indexing.documents.zim_max_pages}'
	out << '\n[indexing.images]\nenabled = ${s.indexing.images.enabled}\nocr = ${s.indexing.images.ocr}\nclip_tags = ${s.indexing.images.clip_tags}\ncaption = ${s.indexing.images.caption}\nmin_file_bytes = ${s.indexing.images.min_file_bytes}\nmax_file_bytes = ${s.indexing.images.max_file_bytes}\nmin_dimension = ${s.indexing.images.min_dimension}\nexcluded_directories = ${toml_list(s.indexing.images.excluded_directories)}'
	out << '\n[models]\ninference_threads = ${s.models.inference_threads}\nocr_printed = ${toml_quote(s.models.ocr_printed)}\nocr_handwriting = ${toml_quote(s.models.ocr_handwriting)}'
	out << '\n[resources]\nmax_inference_threads = ${s.resources.max_inference_threads}\nnice_level = ${s.resources.nice_level}\nionice_idle = ${s.resources.ionice_idle}\npause_on_battery = ${s.resources.pause_on_battery}\nmax_cpu_load_per_core = ${s.resources.max_cpu_load_per_core:.2f}'
	out << '\n[watch]\ndebounce_ms = ${s.watch.debounce_ms}\nreconcile_interval_seconds = ${s.watch.reconcile_interval_seconds}\npoll_interval_ms = ${s.watch.poll_interval_ms}'
	return out.join('\n') + '\n'
}

fn parse_bool_setting(v string) !bool {
	return match v.to_lower() {
		'1', 'true', 'yes', 'on' { true }
		'0', 'false', 'no', 'off' { false }
		else { return error('expected boolean value, got: ${v}') }
	}
}

pub fn apply_setting(mut s DsearchSettings, key string, val string) ! {
	match key {
		'paths.state_dir' { s.paths.state_dir = val }
		'paths.models_dir' { s.paths.models_dir = val }
		'search.default_limit' { s.search.default_limit = val.int() }
		'search.include_hidden' { s.search.include_hidden = parse_bool_setting(val)! }
		'search.scan_max_depth' { s.search.scan_max_depth = val.int() }
		'search.scan_max_results' { s.search.scan_max_results = val.int() }
		'indexing.embeddings_enabled' { s.indexing.embeddings_enabled = parse_bool_setting(val)! }
		'indexing.max_text_chars' { s.indexing.max_text_chars = val.int() }
		'indexing.pdf.enabled' { s.indexing.pdf.enabled = parse_bool_setting(val)! }
		'indexing.pdf.ocr_scanned_pages' { s.indexing.pdf.ocr_scanned_pages = parse_bool_setting(val)! }
		'indexing.pdf.page_limit' { s.indexing.pdf.page_limit = val.int() }
		'indexing.pdf.max_chars' { s.indexing.pdf.max_chars = val.int() }
		'indexing.notes.enabled' { s.indexing.notes.enabled = parse_bool_setting(val)! }
		'indexing.notes.ocr_pages' { s.indexing.notes.ocr_pages = parse_bool_setting(val)! }
		'indexing.notes.page_limit' { s.indexing.notes.page_limit = val.int() }
		'indexing.notes.binary' { s.indexing.notes.binary = val }
		'indexing.documents.enabled' { s.indexing.documents.enabled = parse_bool_setting(val)! }
		'indexing.documents.epub' { s.indexing.documents.epub = parse_bool_setting(val)! }
		'indexing.documents.docx' { s.indexing.documents.docx = parse_bool_setting(val)! }
		'indexing.documents.pptx' { s.indexing.documents.pptx = parse_bool_setting(val)! }
		'indexing.documents.xlsx' { s.indexing.documents.xlsx = parse_bool_setting(val)! }
		'indexing.documents.odf' { s.indexing.documents.odf = parse_bool_setting(val)! }
		'indexing.documents.zim' { s.indexing.documents.zim = parse_bool_setting(val)! }
		'indexing.documents.pim' { s.indexing.documents.pim = parse_bool_setting(val)! }
		'indexing.documents.zim_max_pages' { s.indexing.documents.zim_max_pages = val.int() }
		'indexing.images.enabled' { s.indexing.images.enabled = parse_bool_setting(val)! }
		'indexing.images.ocr' { s.indexing.images.ocr = parse_bool_setting(val)! }
		'indexing.images.clip_tags' { s.indexing.images.clip_tags = parse_bool_setting(val)! }
		'indexing.images.caption' { s.indexing.images.caption = parse_bool_setting(val)! }
		'indexing.images.min_file_bytes' { s.indexing.images.min_file_bytes = val.u64() }
		'indexing.images.max_file_bytes' { s.indexing.images.max_file_bytes = val.u64() }
		'indexing.images.min_dimension' { s.indexing.images.min_dimension = u32(val.int()) }
		'models.inference_threads' { s.models.inference_threads = val.int() }
		'models.ocr_printed' { s.models.ocr_printed = val }
		'models.ocr_handwriting' { s.models.ocr_handwriting = val }
		'resources.max_inference_threads' { s.resources.max_inference_threads = val.int() }
		'resources.nice_level' { s.resources.nice_level = val.int() }
		'resources.ionice_idle' { s.resources.ionice_idle = parse_bool_setting(val)! }
		'resources.pause_on_battery' { s.resources.pause_on_battery = parse_bool_setting(val)! }
		'resources.max_cpu_load_per_core' { s.resources.max_cpu_load_per_core = val.f64() }
		'watch.debounce_ms' { s.watch.debounce_ms = val.u64() }
		'watch.reconcile_interval_seconds' { s.watch.reconcile_interval_seconds = val.u64() }
		'watch.poll_interval_ms' { s.watch.poll_interval_ms = val.u64() }
		else { return error('unsupported config key: ${key}') }
	}
}

fn mutate_string_list(mut list []string, val string, add bool) bool {
	if add {
		if val in list {
			return false
		}
		list << val
		return true
	}
	mut next := []string{cap: list.len}
	mut removed := false
	for item in list {
		if item == val {
			removed = true
			continue
		}
		next << item
	}
	if removed {
		list = next.clone()
	}
	return removed
}

pub fn apply_list_setting(mut s DsearchSettings, key string, val string, add bool, home string) !bool {
	trimmed := val.trim_space()
	if trimmed.len == 0 {
		return error('value cannot be empty')
	}
	return match key {
		'paths.roots', 'roots' {
			norm := expand_home(trimmed, home).trim_right('/')
			mutate_string_list(mut s.paths.roots, norm, add)
		}
		'search.excluded_directories', 'excluded_directories' {
			mutate_string_list(mut s.search.excluded_directories, trimmed, add)
		}
		'search.excluded_extensions', 'excluded_extensions' {
			norm := trimmed.trim_left('.').to_lower()
			mutate_string_list(mut s.search.excluded_extensions, norm, add)
		}
		'indexing.notes.extensions', 'notes.extensions' {
			norm := trimmed.trim_left('.').to_lower()
			mutate_string_list(mut s.indexing.notes.extensions, norm, add)
		}
		'indexing.images.excluded_directories', 'images.excluded_directories' {
			mutate_string_list(mut s.indexing.images.excluded_directories, trimmed, add)
		}
		else {
			return error('unsupported list config key: ${key} (expected: paths.roots, search.excluded_directories, search.excluded_extensions, indexing.notes.extensions, indexing.images.excluded_directories)')
		}
	}
}
