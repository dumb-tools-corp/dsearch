module main

import encoding.binary
import os
import time
import config
import domain
import fs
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
