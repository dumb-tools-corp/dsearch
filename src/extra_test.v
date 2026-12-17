module main

import compress.szip
import encoding.binary
import os
import time
import app
import config
import domain
import fs
import ml
import store

fn mk_tmp(label string) string {
	dir := os.join_path(os.temp_dir(), 'dsearch_ex_${label}_${time.now().unix_milli()}_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn test_content_sniffing_html_and_binary() {
	dir := mk_tmp('sniff')
	defer {
		os.rmdir_all(dir) or {}
	}
	s := config.default_settings()
	ext := fs.CompositeTextExtractor{
		images:    s.indexing.images
		notes:     s.indexing.notes
		documents: s.indexing.documents
	}
	// Extensionless HTML file detected by content sniffing!
	html_p := os.join_path(dir, 'readme_no_ext')
	html := '<!DOCTYPE html><html><head><title>Carnot Cycle</title><style>body{color:red}</style></head><body><script>var x=1;</script><h1>Efficiency</h1><p>Heat engines &amp; entropy.</p></body></html>'
	os.write_file(html_p, html) or { panic(err) }
	assert ext.classify(html_p, u64(html.len)) == .html
	txt := ext.extract_text(html_p, u64(html.len))
	assert txt.contains('Carnot Cycle')
	assert txt.contains('Heat engines & entropy.')
	assert !txt.contains('color:red')
	assert !txt.contains('var x=1')

	// Extensionless UTF-8 code file detected as plain_text, binary rejected.
	code_p := os.join_path(dir, 'Makefile')
	os.write_file(code_p, 'all:\n\techo hello\n') or { panic(err) }
	assert ext.classify(code_p, 17) == .plain_text

	bin_p := os.join_path(dir, 'blob.dat')
	os.write_file_array(bin_p, [u8(0x7f), `E`, `L`, `F`, 0x00, 0x02, 0x01, 0x00]) or { panic(err) }
	assert ext.classify(bin_p, 8) == .binary
}

fn test_lemmatization_and_paraphrase_matching() {
	dir := mk_tmp('lemma')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut repo := store.open_repo(os.join_path(dir, 'index.db')) or { panic(err) }
	defer {
		repo.close()
	}
	p := '/tmp/linear_notes.md'
	repo.upsert_document(&domain.FileEntry{ path: p, mtime: 1000, size: 100 }, 'linear_notes.md',
		'Eigenvalues of symmetric matrices and how children went to school.', true, 'h1') or { panic(err) }

	// Searching singular/base forms finds irregular plurals/past tense via lemmatizer!
	h1 := repo.search('matrix eigenvalue', 5, 'content') or { panic(err) }
	assert h1.len == 1 && h1[0].path == p
	h2 := repo.search('child go school', 5, 'content') or { panic(err) }
	assert h2.len == 1 && h2[0].path == p
}

fn test_native_openzim_v6_reader() {
	dir := mk_tmp('zim')
	defer {
		os.rmdir_all(dir) or {}
	}
	zim_path := os.join_path(dir, 'wiki.zim')
	// Build a valid minimal OpenZIM v6 file with 1 uncompressed HTML article.
	mime_pos := u64(80)
	mime_tbl := 'text/html\x00\x00'.bytes()
	url_ptr_pos := mime_pos + u64(mime_tbl.len)
	dir_pos := url_ptr_pos + 8
	// Dir entry: mime(2)=0, paramLen(1)=0, ns(1)='C', rev(4)=0, cluster(4)=0, blob(4)=0, url\0, title\0
	mut dir_ent := []u8{len: 16}
	dir_ent[3] = `C`
	dir_ent << 'thermo.html\x00Thermodynamics Intro\x00'.bytes()
	cluster_ptr_pos := dir_pos + u64(dir_ent.len)
	cluster_pos := cluster_ptr_pos + 8
	// Uncompressed cluster (info=1), 2 x 4-byte offsets [8, 8+body.len], then HTML blob.
	article_html := '<html><body><h1>Second Law</h1><p>Entropy never decreases in an isolated system.</p></body></html>'.bytes()
	mut cluster := []u8{len: 9}
	cluster[0] = 1 // uncompressed, 32-bit offsets
	binary.little_endian_put_u32(mut cluster[1..5], 8)
	binary.little_endian_put_u32(mut cluster[5..9], u32(8 + article_html.len))
	cluster << article_html

	mut hdr := []u8{len: 80}
	binary.little_endian_put_u32(mut hdr[0..4], 0x044d495a)
	binary.little_endian_put_u32(mut hdr[24..28], 1) // articleCount
	binary.little_endian_put_u32(mut hdr[28..32], 1) // clusterCount
	binary.little_endian_put_u64(mut hdr[32..40], url_ptr_pos)
	binary.little_endian_put_u64(mut hdr[48..56], cluster_ptr_pos)
	binary.little_endian_put_u64(mut hdr[56..64], mime_pos)

	mut url_ptr := []u8{len: 8}
	binary.little_endian_put_u64(mut url_ptr, dir_pos)
	mut cl_ptr := []u8{len: 8}
	binary.little_endian_put_u64(mut cl_ptr, cluster_pos)

	mut blob := []u8{}
	blob << hdr
	blob << mime_tbl
	blob << url_ptr
	blob << dir_ent
	blob << cl_ptr
	blob << cluster
	os.write_file_array(zim_path, blob) or { panic(err) }

	pages := fs.extract_zim_pages(zim_path, 10)
	assert pages.len == 1
	assert pages[0].body.contains('Thermodynamics Intro')
	assert pages[0].body.contains('Entropy never decreases in an isolated system.')
}

fn test_ics_and_vcf_parsing_and_filters() {
	dir := mk_tmp('pim')
	defer {
		os.rmdir_all(dir) or {}
	}
	s := config.default_settings()
	ext := fs.CompositeTextExtractor{
		images:    s.indexing.images
		notes:     s.indexing.notes
		documents: s.indexing.documents
	}
	ics_p := os.join_path(dir, 'cal_no_ext')
	ics := 'BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nSUMMARY:Dentist Appointment\r\nDTSTART:20261218T103000Z\r\nLOCATION:Main St Clinic\r\nDESCRIPTION:Bring insurance\\, arrive\r\n  early\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n'
	os.write_file(ics_p, ics) or { panic(err) }
	assert ext.classify(ics_p, u64(ics.len)) == .calendar
	ev_pages := fs.extract_ics_entries(ics_p)
	assert ev_pages.len == 1
	assert ev_pages[0].body.contains('[Event] Dentist Appointment')
	assert ev_pages[0].body.contains('2026-12-18 10:30')
	assert ev_pages[0].body.contains('Main St Clinic')
	assert ev_pages[0].body.contains('Bring insurance, arrive early')

	vcf_p := os.join_path(dir, 'contacts.vcf')
	vcf := 'BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Jane Doe\r\nORG:Acme Corp\r\nTITLE:Engineer\r\nEMAIL:jane@acme.com\r\nTEL:+1-555-0100\r\nEND:VCARD\r\n'
	os.write_file(vcf_p, vcf) or { panic(err) }
	assert ext.classify(vcf_p, u64(vcf.len)) == .contact
	vc_pages := fs.extract_vcf_entries(vcf_p)
	assert vc_pages.len == 1
	assert vc_pages[0].body.contains('[Contact] Jane Doe')
	assert vc_pages[0].body.contains('Acme Corp (Engineer)')
	assert vc_pages[0].body.contains('jane@acme.com')

	q_ev := domain.parse_query('type:event dentist')
	assert q_ev.matches_file(ics_p, 'event', 1000)
	assert !q_ev.matches_file(vcf_p, 'contact', 1000)
	q_ct := domain.parse_query('type:contact jane')
	assert q_ct.matches_file(vcf_p, 'contact', 1000)
	assert !q_ct.matches_file(ics_p, 'event', 1000)
}

fn test_image_pipeline_order_and_png_metadata() {
	dir := mk_tmp('imgmeta')
	defer {
		os.rmdir_all(dir) or {}
	}
	// Minimal PNG with a tEXt chunk ("Title\0Leaning Tower of Pisa")
	mut png := [u8(0x89), `P`, `N`, `G`, 0x0d, 0x0a, 0x1a, 0x0a]
	payload := 'Title\x00Leaning Tower of Pisa'.bytes()
	mut len_b := []u8{len: 4}
	binary.big_endian_put_u32(mut len_b, u32(payload.len))
	png << len_b
	png << 'tEXt'.bytes()
	png << payload
	png << [u8(0), 0, 0, 0] // dummy CRC
	p := os.join_path(dir, 'tower.png')
	os.write_file_array(p, png) or { panic(err) }

	meta := fs.extract_image_metadata(p)
	assert meta.contains('Title: Leaning Tower of Pisa')

	ic := domain.CachedImage{
		ocr_text:     'PISA 1173'
		meta_text:    meta
		tags_text:    'Leaning Tower of Pisa'
		caption_text: 'a white leaning bell tower under blue sky'
	}
	body := domain.format_image_body(&ic)
	i_ocr := body.index('[OCR]') or { -1 }
	i_meta := body.index('[Meta]') or { -1 }
	i_tags := body.index('[Tags]') or { -1 }
	i_cap := body.index('[Caption]') or { -1 }
	assert i_ocr >= 0 && i_ocr < i_meta && i_meta < i_tags && i_tags < i_cap
}

fn test_rawstroke_note_defaults_and_excalidraw() {
	s := config.default_settings()
	assert s.indexing.notes.binary == 'rawstroke'
	assert s.indexing.notes.matches_extension('excalidraw')
	assert s.indexing.notes.matches_extension('scrvn')

	dir := mk_tmp('rawstroke')
	defer {
		os.rmdir_all(dir) or {}
	}
	ex_path := os.join_path(dir, 'sketch.excalidraw')
	ex_json := '{"type":"excalidraw","version":2,"elements":[{"type":"text","id":"t1","x":10,"y":20,"width":200,"height":30,"text":"Carnot Cycle Notes","fontSize":20,"strokeColor":"#000000"}]}'
	os.write_file(ex_path, ex_json) or { panic(err) }

	ext := fs.CompositeTextExtractor{
		images:    s.indexing.images
		notes:     s.indexing.notes
		documents: s.indexing.documents
	}
	assert ext.classify(ex_path, u64(ex_json.len)) == .note
	assert fs.is_note_document_path(ex_path)
	assert domain.resolve_entry_kind(ex_path, false, true, '') == 'note'
	assert domain.parse_query('type:note carnot').matches_file(ex_path, '', 1000)

	if _ := config.resolve_executable('rawstroke') {
		pages := fs.extract_note_pages_with_bin(ex_path, 'rawstroke', 10)
		assert pages.len == 1
		assert pages[0].body.contains('Carnot Cycle Notes')

		prev := fs.render_note_page_with_bin(ex_path, 1, dir, 'rawstroke') or {
			panic('rawstroke render failed')
		}
		assert os.is_file(prev)
	}
}

fn test_default_config_excludes_code_files() {
	s := config.default_settings()
	for ext in ['c', 'h', 'cpp', 'rs', 'go', 'v', 'py', 'js', 'ts', 'tsx', 'java', 'sh', 'lua', 'css'] {
		assert ext in s.search.excluded_extensions
	}
	for kept in ['md', 'txt', 'pdf', 'html', 'docx', 'scrvn', 'excalidraw', 'png'] {
		assert kept !in s.search.excluded_extensions
	}

	dir := mk_tmp('exclude_code')
	defer {
		os.rmdir_all(dir) or {}
	}
	for name in ['main.v', 'app.ts', 'engine.cpp', 'header.h', 'script.py', 'notes.md', 'paper.txt'] {
		os.write_file(os.join_path(dir, name), 'hello world') or { panic(err) }
	}
	scanned := fs.new_scanner([dir], s.search.excluded_directories, s.search.excluded_extensions,
		s.search.include_hidden).scan(4, 100)
	names := scanned.map(os.base(it.path))
	assert 'notes.md' in names
	assert 'paper.txt' in names
	for code_name in ['main.v', 'app.ts', 'engine.cpp', 'header.h', 'script.py'] {
		assert code_name !in names
	}

	// Verify TOML round-trip preserves excluded_extensions.
	rt := config.parse_settings_toml(config.settings_to_toml(&s)) or { panic(err) }
	assert rt.search.excluded_extensions == s.search.excluded_extensions
}

fn test_dependency_check_pdfium_and_poppler() {
	mut cfg := config.AppConfig{
		settings: config.default_settings()
	}
	cfg.settings.indexing.notes.enabled = false
	cfg.settings.indexing.pdf.enabled = true
	// With PDFium available, Poppler binaries are optional and check succeeds.
	cfg.ensure_required_dependencies(true) or { panic('expected pdfium_ok=true to pass: ${err}') }
}

fn test_scanner_dsearchignore_and_truncation() {
	dir := mk_tmp('dsearchignore')
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, '.dsearchignore'), '# comment\nsecret_*.txt\nignored_dir/\n') or {
		panic(err)
	}
	os.mkdir_all(os.join_path(dir, 'ignored_dir')) or { panic(err) }
	os.mkdir_all(os.join_path(dir, 'keep_dir')) or { panic(err) }
	os.write_file(os.join_path(dir, 'secret_key.txt'), 'hidden') or { panic(err) }
	os.write_file(os.join_path(dir, 'ignored_dir', 'doc.md'), 'skip me') or { panic(err) }
	os.write_file(os.join_path(dir, 'keep_dir', 'notes.md'), 'keep me') or { panic(err) }
	os.write_file(os.join_path(dir, 'readme.md'), 'hello') or { panic(err) }

	sc := fs.new_scanner([dir], [], [], false)
	res := sc.scan_with_status(6, 100)
	assert !res.truncated
	names := res.entries.map(os.base(it.path))
	assert 'readme.md' in names
	assert 'notes.md' in names
	assert 'secret_key.txt' !in names
	assert 'ignored_dir' !in names
	assert 'doc.md' !in names
	assert sc.is_path_excluded(os.join_path(dir, 'secret_key.txt'), false)
	assert !sc.is_path_excluded(os.join_path(dir, 'readme.md'), false)

	// Truncation flag must trigger when max_results is smaller than directory entries.
	trunc := sc.scan_with_status(6, 1)
	assert trunc.truncated
	assert trunc.entries.len == 1
}

fn test_rename_and_remove_prefix_sql_wildcards() {
	dir := mk_tmp('sql_wildcards')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut repo := store.open_repo(os.join_path(dir, 'index.db')) or { panic(err) }
	defer {
		repo.close()
	}
	p_pct := '/tmp/100%_notes/alpha.md'
	p_sib := '/tmp/100X_notes/beta.md'
	p_und := '/tmp/a_b/one.md'
	p_und_sib := '/tmp/axb/two.md'
	for p in [p_pct, p_sib, p_und, p_und_sib] {
		repo.upsert_document(&domain.FileEntry{ path: p, mtime: 1000, size: 10 }, os.base(p),
			'sample content', true, 'h1') or { panic(err) }
	}
	// Renaming /tmp/100%_notes must NOT touch /tmp/100X_notes!
	repo.rename_path('/tmp/100%_notes', '/tmp/renamed_pct', true) or { panic(err) }
	paths_after_rename := (repo.all_indexed_paths() or { panic(err) }).map(it.path)
	assert '/tmp/renamed_pct/alpha.md' in paths_after_rename
	assert p_sib in paths_after_rename
	assert p_pct !in paths_after_rename

	// Removing /tmp/a_b must NOT touch /tmp/axb!
	removed := repo.remove_prefix('/tmp/a_b') or { panic(err) }
	assert removed == 1
	paths_after_rm := (repo.all_indexed_paths() or { panic(err) }).map(it.path)
	assert p_und !in paths_after_rm
	assert p_und_sib in paths_after_rm
}

fn test_substring_filename_files_trigram_and_sql_filters() {
	dir := mk_tmp('search_improvements')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut repo := store.open_repo(os.join_path(dir, 'index.db')) or { panic(err) }
	defer {
		repo.close()
	}
	ns_2026 := i64(1_780_000_000) * 1_000_000_000
	ns_2020 := i64(1_590_000_000) * 1_000_000_000

	p_sub := '/tmp/MECE/mece312_thermo_notes.md'
	p_old := '/tmp/MECE/old_thermo_archive.md'
	p_typo := '/tmp/docs/lecture.md'
	repo.upsert_document(&domain.FileEntry{ path: p_sub, mtime: ns_2026, size: 100, entry_kind: 'doc' },
		'mece312_thermo_notes.md', 'general class syllabus', true, 'h1') or { panic(err) }
	repo.upsert_document(&domain.FileEntry{ path: p_old, mtime: ns_2020, size: 100, entry_kind: 'doc' },
		'old_thermo_archive.md', 'heat transfer formulas', true, 'h2') or { panic(err) }
	repo.upsert_document(&domain.FileEntry{ path: p_typo, mtime: ns_2026, size: 100, entry_kind: 'doc' },
		'lecture.md', 'Classical thermodynamics and Carnot cycle analysis', true, 'h3') or {
		panic(err)
	}

	// 1. Substring filename search in default `all` mode finds `mece312_thermo_notes.md`.
	sub_hits := repo.search('thermo', 10, 'all') or { panic(err) }
	assert sub_hits.any(it.path == p_sub)

	// 2. Non-PDF typo fallback via `files_trigram` finds `thermodynamics` for typo `thermodynamcs`.
	tri_hits := repo.search('thermodynamcs', 10, 'content') or { panic(err) }
	assert tri_hits.len >= 1 && tri_hits[0].path == p_typo

	// 3. Nanosecond mtime `after:` filter pushed into SQL excludes 2020 file and keeps 2026 file!
	parsed_after := domain.parse_query('after:2025-01-01 in:MECE thermo')
	assert parsed_after.matches_file(p_sub, 'doc', ns_2026)
	assert !parsed_after.matches_file(p_old, 'doc', ns_2020)
	filt_hits := repo.search_filtered(&parsed_after, 10, 'all') or { panic(err) }
	assert filt_hits.any(it.path == p_sub)
	assert !filt_hits.any(it.path == p_old)

	// 4. Filter-only recent listing pushes `after:` into SQL.
	only_after := domain.parse_query('after:2025-01-01')
	recent := repo.list_recent_files_filtered(&only_after, 10) or { panic(err) }
	assert recent.any(it.path == p_sub)
	assert !recent.any(it.path == p_old)
}

fn test_sync_service_e2e_targeted_and_truncation_safety() {
	dir := mk_tmp('sync_e2e')
	defer {
		os.rmdir_all(dir) or {}
	}
	root := os.join_path(dir, 'root')
	ext_dir := os.join_path(dir, 'outside')
	state_dir := os.join_path(dir, 'state')
	os.mkdir_all(root) or { panic(err) }
	os.mkdir_all(ext_dir) or { panic(err) }
	os.mkdir_all(state_dir) or { panic(err) }

	f1 := os.join_path(root, 'alpha.md')
	f2 := os.join_path(root, 'beta.md')
	f_code := os.join_path(root, 'skip.cpp')
	f_pin := os.join_path(ext_dir, 'pinned.md')
	os.write_file(f1, 'Thermodynamics chapter one') or { panic(err) }
	os.write_file(f2, 'Fluid mechanics chapter two') or { panic(err) }
	os.write_file(f_code, 'int main() { return 0; }') or { panic(err) }
	os.write_file(f_pin, 'Pinned external document') or { panic(err) }

	mut s := config.default_settings()
	s.paths.roots = [root]
	s.indexing.embeddings_enabled = false
	s.indexing.images.enabled = false
	s.resources.pause_on_battery = false
	s.resources.max_cpu_load_per_core = 0.0

	mut cfg := config.AppConfig{
		state_dir:         state_dir
		db_path:           os.join_path(state_dir, 'index.db')
		cache_txt:         os.join_path(state_dir, 'file-index.txt')
		rev_file:          os.join_path(state_dir, 'index.rev')
		daemon_state_path: os.join_path(state_dir, 'daemon-state.json')
		search_roots:      [root]
		settings:          s
	}
	mut repo := store.open_repo(cfg.db_path) or { panic(err) }
	defer {
		repo.close()
	}
	scanner := fs.new_scanner(cfg.search_roots, cfg.settings.search.excluded_directories,
		cfg.settings.search.excluded_extensions, false)
	extractor := fs.CompositeTextExtractor{
		images:    cfg.settings.indexing.images
		notes:     cfg.settings.indexing.notes
		documents: cfg.settings.indexing.documents
	}
	engine := ml.MlEngine{}
	mut svc := app.SyncService{
		cfg:       &cfg
		repo:      &repo
		scanner:   &scanner
		extractor: &extractor
		ml:        &engine
	}

	// 1. Full sync indexes markdown docs and excludes .cpp code file.
	sum1 := svc.sync_fast(false) or { panic(err) }
	assert sum1.updated == 2
	indexed1 := (repo.all_indexed_paths() or { panic(err) }).map(it.path)
	assert f1 in indexed1 && f2 in indexed1 && f_code !in indexed1

	// 2. Pin an external file and ensure subsequent full sync preserves it.
	svc.sync_target(f_pin, false) or { panic(err) }
	svc.sync_fast(false) or { panic(err) }
	indexed2 := (repo.all_indexed_paths() or { panic(err) }).map(it.path)
	assert f_pin in indexed2

	// 3. Targeted sync_paths updates modified file and removes deleted file without full scan.
	f3 := os.join_path(root, 'gamma.md')
	os.write_file(f3, 'New quantum notes') or { panic(err) }
	os.rm(f2) or { panic(err) }
	sum_t := svc.sync_paths([f3, f2], false) or { panic(err) }
	assert sum_t.updated == 1 && sum_t.removed == 1
	indexed3 := (repo.all_indexed_paths() or { panic(err) }).map(it.path)
	assert f3 in indexed3 && f2 !in indexed3 && f1 in indexed3

	// 4. Truncation safety: hitting scan_max_results=1 must NOT purge existing indexed files!
	cfg.settings.search.scan_max_results = 1
	sum_trunc := svc.sync_fast(false) or { panic(err) }
	assert sum_trunc.removed == 0
	indexed4 := (repo.all_indexed_paths() or { panic(err) }).map(it.path)
	assert f1 in indexed4 && f3 in indexed4 && f_pin in indexed4
}

fn test_preview_cache_pruning_and_config_cli_helpers() {
	dir := mk_tmp('cache_cfg')
	defer {
		os.rmdir_all(dir) or {}
	}
	os.mkdir_all(os.join_path(dir, 'pdf-pages', 'validkey')) or { panic(err) }
	os.mkdir_all(os.join_path(dir, 'pdf-pages', 'stalekey')) or { panic(err) }
	os.mkdir_all(os.join_path(dir, 'note-pages', 'stale_note')) or { panic(err) }
	os.mkdir_all(os.join_path(dir, 'doc-previews')) or { panic(err) }
	os.mkdir_all(os.join_path(dir, 'pdf-images', 'leftover-p1')) or { panic(err) }
	os.write_file(os.join_path(dir, 'doc-previews', 'validkey.png'), 'ok') or { panic(err) }
	os.write_file(os.join_path(dir, 'doc-previews', 'olddoc.png'), 'stale') or { panic(err) }

	pruned := fs.prune_preview_cache(dir, {
		'validkey': true
	})
	assert pruned == 4
	assert os.is_dir(os.join_path(dir, 'pdf-pages', 'validkey'))
	assert !os.exists(os.join_path(dir, 'pdf-pages', 'stalekey'))
	assert !os.exists(os.join_path(dir, 'note-pages', 'stale_note'))
	assert os.is_file(os.join_path(dir, 'doc-previews', 'validkey.png'))
	assert !os.exists(os.join_path(dir, 'doc-previews', 'olddoc.png'))
	assert !os.exists(os.join_path(dir, 'pdf-images', 'leftover-p1'))

	// Config set / add / remove helpers
	mut s := config.default_settings()
	config.apply_setting(mut s, 'watch.debounce_ms', '750') or { panic(err) }
	assert s.watch.debounce_ms == 750
	config.apply_setting(mut s, 'indexing.documents.epub', 'false') or { panic(err) }
	assert !s.indexing.documents.epub
	assert config.apply_list_setting(mut s, 'search.excluded_extensions', '.XYZ', true, '/home/u') or {
		panic(err)
	}
	assert 'xyz' in s.search.excluded_extensions
	assert !(config.apply_list_setting(mut s, 'search.excluded_extensions', 'xyz', true, '/home/u') or {
		panic(err)
	})
	assert config.apply_list_setting(mut s, 'search.excluded_extensions', 'xyz', false, '/home/u') or {
		panic(err)
	}
	assert 'xyz' !in s.search.excluded_extensions
	assert config.apply_list_setting(mut s, 'paths.roots', '~/Notes/', true, '/home/u') or {
		panic(err)
	}
	assert '/home/u/Notes' in s.paths.roots
}

fn test_inotify_watcher_filters_excluded_extensions_and_tracks_paths() {
	dir := mk_tmp('inotify_ext')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut w := fs.new_inotify_watcher([dir], ['.git'], ['cpp', 'tmp'], false, 4) or { panic(err) }
	defer {
		w.close()
	}
	// Writing an excluded extension must NOT mark batch dirty.
	os.write_file(os.join_path(dir, 'ignored.cpp'), 'int x = 1;') or { panic(err) }
	ev1 := w.poll_events(100) or { panic(err) }
	assert !ev1.dirty

	// Writing a tracked markdown file must produce a targeted path event without full_rescan.
	md_path := os.join_path(dir, 'tracked.md')
	os.write_file(md_path, 'hello inotify') or { panic(err) }
	ev2 := w.poll_events(250) or { panic(err) }
	assert ev2.dirty
	assert !ev2.full_rescan
	assert md_path in ev2.paths
}

fn test_html_script_lt_operator_and_natural_slide_order() {
	html := '<!DOCTYPE html><html><head><title>Heat</title><script>for (let i = 0; i < 10; i++) { if (a < b && c < d) console.log(i); }</script><style>body > p { content: "<"; }</style></head><body><h1>Carnot Cycle</h1><p>Efficiency depends on temperature.</p></body></html>'
	txt := fs.extract_html_text(html.bytes())
	assert txt.contains('Carnot Cycle')
	assert txt.contains('Efficiency depends on temperature.')
	assert !txt.contains('console.log')
	assert !txt.contains('content:')

	// Natural numeric sort for PPTX slides: slide2 must appear before slide10.
	dir := mk_tmp('pptx_nat')
	defer {
		os.rmdir_all(dir) or {}
	}
	pptx_path := os.join_path(dir, 'deck.pptx')
	mut z := szip.open(pptx_path, .default_compression, .write) or { panic(err) }
	for item in [['ppt/slides/slide10.xml', 'SLIDE_TEN'], ['ppt/slides/slide2.xml', 'SLIDE_TWO'],
		['ppt/slides/slide1.xml', 'SLIDE_ONE']] {
		z.open_entry(item[0]) or { panic(err) }
		z.write_entry('<p:sld><a:t>${item[1]}</a:t></p:sld>'.bytes()) or { panic(err) }
		z.close_entry()
	}
	z.close()
	extracted := fs.extract_archive_document_text(pptx_path, 'pptx')
	i1 := extracted.index('SLIDE_ONE') or { -1 }
	i2 := extracted.index('SLIDE_TWO') or { -1 }
	i10 := extracted.index('SLIDE_TEN') or { -1 }
	assert i1 >= 0 && i1 < i2 && i2 < i10
}

fn test_png_itxt_and_utf8_truncate() {
	dir := mk_tmp('itxt')
	defer {
		os.rmdir_all(dir) or {}
	}
	// Minimal PNG with an uncompressed UTF-8 iTXt Description chunk.
	mut png := [u8(0x89), `P`, `N`, `G`, 0x0d, 0x0a, 0x1a, 0x0a]
	payload := 'Description\x00\x00\x00en\x00\x00Café Thermo Notes'.bytes()
	mut len_b := []u8{len: 4}
	binary.big_endian_put_u32(mut len_b, u32(payload.len))
	png << len_b
	png << 'iTXt'.bytes()
	png << payload
	png << [u8(0), 0, 0, 0]
	p := os.join_path(dir, 'cafe.png')
	os.write_file_array(p, png) or { panic(err) }

	meta := fs.extract_image_metadata(p)
	assert meta.contains('Description: Café Thermo Notes')

	// UTF-8 byte truncation must never split a 3-byte rune (`∫` = 0xE2 0x88 0xAB).
	s := 'ab∫cd'
	assert domain.utf8_truncate_bytes(s, 3) == 'ab'
	assert domain.utf8_truncate_bytes(s, 4) == 'ab'
	assert domain.utf8_truncate_bytes(s, 5) == 'ab∫'
}

fn test_before_negative_filters_rrf_boost_and_clip_pending() {
	dir := mk_tmp('neg_filters')
	defer {
		os.rmdir_all(dir) or {}
	}
	db_path := os.join_path(dir, 'index.db')
	mut repo := store.open_repo(db_path) or { panic(err) }
	defer {
		repo.close()
	}
	ns_2023 := i64(1_690_000_000) * 1_000_000_000
	ns_2025 := i64(1_750_000_000) * 1_000_000_000
	ns_2026 := i64(1_785_000_000) * 1_000_000_000

	p_keep := '/tmp/study/carnot.md'
	p_arch := '/tmp/archive/carnot_old.md'
	p_img := '/tmp/study/carnot_photo.png'
	repo.upsert_document(&domain.FileEntry{ path: p_keep, mtime: ns_2025, size: 100, entry_kind: 'doc' },
		'carnot.md', 'Carnot cycle heat engine efficiency', true, 'h1') or { panic(err) }
	repo.upsert_document(&domain.FileEntry{ path: p_arch, mtime: ns_2023, size: 100, entry_kind: 'doc' },
		'carnot_old.md', 'Carnot cycle old notes', true, 'h2') or { panic(err) }
	repo.upsert_document(&domain.FileEntry{ path: p_img, mtime: ns_2026, size: 4096, entry_kind: 'image' },
		'carnot_photo.png', '', false, 'h3') or { panic(err) }

	q := domain.parse_query('after:2024-01-01 before:2026-01-01 -in:archive -type:image carnot')
	assert !q.allows_images()
	hits := repo.search_filtered(&q, 10, 'all') or { panic(err) }
	assert hits.len == 1 && hits[0].path == p_keep

	// Pending work must detect image with has_body=0 missing CLIP embedding, then drop to 0 once embedded.
	pw1 := store.query_pending_work(db_path, 'minilm-test')
	assert pw1.image_embed_pending == 1
	repo.upsert_embedding(p_img, ml.clip_model_id, 'clip', [f32(1.0), 0.0, 0.0, 0.0], 'h3') or {
		panic(err)
	}
	pw2 := store.query_pending_work(db_path, 'minilm-test')
	assert pw2.image_embed_pending == 0

	// RRF must rank exact filename hit above an equal-rank hit without filename bonus.
	fused := app.reciprocal_rank_fusion([
		[
			domain.SearchHit{ path: '/a.md', name: 'a.md', fts: 5.0, has_explain: true, explain: domain.ScoreBreakdown{ channels: ['bm25'] } },
		],
		[
			domain.SearchHit{ path: '/exact.md', name: 'exact.md', fts: 5.0, has_explain: true, explain: domain.ScoreBreakdown{ filename_bonus: 950.0, channels: ['filename'] } },
		],
	], 5)
	assert fused.len == 2 && fused[0].path == '/exact.md'
	assert fs.max_text_chars == 2_500_000

	// Configurable indexing.max_text_chars & indexing.pdf.max_chars round-trip + apply_setting.
	mut cfg_s := config.default_settings()
	assert cfg_s.indexing.max_text_chars == 2_500_000
	assert cfg_s.indexing.pdf.max_chars == 2_500_000
	config.apply_setting(mut cfg_s, 'indexing.max_text_chars', '3000000') or { panic(err) }
	config.apply_setting(mut cfg_s, 'indexing.pdf.max_chars', '4000000') or { panic(err) }
	rt_s := config.parse_settings_toml(config.settings_to_toml(&cfg_s)) or { panic(err) }
	assert rt_s.indexing.max_text_chars == 3_000_000
	assert rt_s.indexing.pdf.max_chars == 4_000_000

	// CompositeTextExtractor respects custom max_text_chars on extraction.
	p_lim := os.join_path(dir, 'long.txt')
	os.write_file(p_lim, 'abcdefghij') or { panic(err) }
	lim_ext := fs.CompositeTextExtractor{
		max_text_chars: 5
	}
	assert lim_ext.extract_text(p_lim, 10) == 'abcde'
}
