module main

import compress.szip
import math
import os
import time
import app
import config
import domain
import fs
import ml
import store

fn make_temp_dir(label string) string {
	dir := os.join_path(os.temp_dir(), 'dsearch_test_${label}_${time.now().unix_milli()}_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn test_tokenizer_stopwords_and_math() {
	toks := domain.tokenize_content('The 1 kg sample of moist air is taken as the closed system at 1 bar.')
	assert 'moist' in toks
	assert 'air' in toks
	assert 'closed' in toks
	assert 'system' in toks
	assert 'bar' in toks
	assert 'the' !in toks
	assert 'of' !in toks
	assert 'is' !in toks
	assert 'as' !in toks
	assert 'at' !in toks

	math_toks := domain.tokenize_content('Compute ∫ sin(θ) + π * x² dx')
	assert 'integral' in math_toks
	assert 'theta' in math_toks
	assert 'pi' in math_toks
	assert 'x' in math_toks
}

fn test_tfidf_and_normalization() {
	tws := domain.extract_doc_terms('/tmp/thermo.pdf', 'Thermodynamics Notes',
		'entropy entropy closed system closed')
	mut terms := map[string]f64{}
	for tw in tws {
		terms[tw.term] = tw.weight
	}
	assert terms['w:entropy'] > terms['w:system']
	assert 'b:closed_system' in terms
	assert 'w:thermodynamics' in terms

	idf_rare := domain.compute_idf(100, 1)
	idf_common := domain.compute_idf(100, 80)
	assert idf_rare > idf_common

	raw := [
		domain.TermWeight{ term: 'w:a', weight: 3.0 },
		domain.TermWeight{ term: 'w:b', weight: 4.0 },
	]
	normed := domain.normalize_doc_weights(raw, true)
	mut sum_sq := 0.0
	for item in normed {
		sum_sq += item.weight * item.weight
	}
	assert math.abs(sum_sq - 1.0) < 1e-6
}

fn test_query_filters() {
	p := domain.parse_query('type:pdf in:MECE after:2025-01-01 moist air closed system')
	assert p.text == 'moist air closed system'
	assert !p.allows_images()
	assert p.matches_file('/home/u/MECE 312/thermo.pdf', 'pdf', 1_760_000_000)
	assert !p.matches_file('/home/u/MECE 312/photo.png', 'image', 1_760_000_000)
	assert !p.matches_file('/home/u/HIST 101/thermo.pdf', 'pdf', 1_760_000_000)

	p_img := domain.parse_query('sunset beach')
	assert p_img.allows_images()
}

fn test_ranker_smooth_bm25_and_similarity() {
	b_low := domain.compute_lexical_breakdown(0.1, 10.0, true, true, 5.0, 1.0, 0.0)
	b_high := domain.compute_lexical_breakdown(0.1, 30.0, true, true, 5.0, 1.0, 0.0)
	assert b_high.bm25_points > b_low.bm25_points
	assert b_high.bm25_points < 600.0

	assert domain.fuzzy_token_similarity('entropy', 'entopy') >= 0.78
	assert domain.fuzzy_token_similarity('polar', 'polor') >= 0.78
	assert domain.fuzzy_token_similarity('entropy', 'banana') < 0.5
}

fn make_box(text string, x0 f64, y0 f64, x1 f64, y1 f64) domain.OcrBox {
	return domain.OcrBox{
		text: text
		score: 0.99
		box_pts: [[x0, y0], [x1, y0], [x1, y1], [x0, y1]]
	}
}

fn test_layout_markdown_ordering() {
	boxes := [
		make_box('world', 120, 10, 200, 30),
		make_box('Hello', 10, 12, 100, 30),
		make_box('Second line', 10, 60, 150, 80),
	]
	md := domain.format_markdown(boxes)
	assert md.contains('Hello world')
	assert md.contains('Second line')
}

fn test_image_header_png_dimensions() {
	dir := make_temp_dir('png')
	defer {
		os.rmdir_all(dir) or {}
	}
	png_path := os.join_path(dir, 'sample.png')
	mut bytes := []u8{len: 24}
	sig := [u8(0x89), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
	for i, b in sig {
		bytes[i] = b
	}
	// Width = 640 (0x00000280), Height = 480 (0x000001E0)
	bytes[18] = 0x02
	bytes[19] = 0x80
	bytes[22] = 0x01
	bytes[23] = 0xE0
	os.write_file_array(png_path, bytes) or { panic(err) }

	dims := fs.get_image_dimensions(png_path) or { panic('failed to read PNG dims') }
	assert dims.width == 640
	assert dims.height == 480

	scanner := fs.new_scanner([dir], [], [], false)
	scanned := scanner.scan(4, 100)
	assert scanned.len == 1
	assert scanned[0].mtime > 1_000_000_000_000_000_000
}

fn test_pure_v_docx_zip_xml_extraction() {
	dir := make_temp_dir('docx')
	defer {
		os.rmdir_all(dir) or {}
	}
	docx_path := os.join_path(dir, 'notes.docx')
	mut z := szip.open(docx_path, .default_compression, .write) or { panic(err) }
	z.open_entry('word/document.xml') or { panic(err) }
	xml := '<?xml version="1.0"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>Adiabatic</w:t></w:r><w:r><w:t> compression &amp; enthalpy</w:t></w:r></w:p></w:body></w:document>'
	z.write_entry(xml.bytes()) or { panic(err) }
	z.close_entry()
	z.close()

	s := config.default_settings()
	extractor := fs.CompositeTextExtractor{
		images: s.indexing.images
		notes: s.indexing.notes
		documents: s.indexing.documents
	}
	txt := extractor.extract_text(docx_path, u64(os.file_size(docx_path)))
	assert txt.contains('Adiabatic')
	assert txt.contains('compression & enthalpy')
}

fn test_chunking_plain_and_paged() {
	long_text := 'Entropy measures irreversibility in a closed thermodynamic system. '.repeat(40)
	chunks := ml.chunk_plain_text(long_text)
	assert chunks.len >= 2
	assert chunks[0].page_no == 0
	assert chunks[0].text.len > 0

	pages := [
		fs.ExtractedPage{ page_no: 1, body: 'Chapter 1: Introduction to fluid mechanics.' },
		fs.ExtractedPage{ page_no: 2, body: 'Chapter 2: Bernoulli equation along a streamline.' },
	]
	pchunks := ml.chunk_paged_text(pages)
	assert pchunks.len == 2
	assert pchunks[0].page_no == 1
	assert pchunks[1].page_no == 2
}

fn test_sqlite_v11_maxsim_deep_pdf_phrase_and_trigram() {
	dir := make_temp_dir('db')
	defer {
		os.rmdir_all(dir) or {}
	}
	db_path := os.join_path(dir, 'index.db')
	repo := store.open_repo(db_path) or { panic(err) }

	pdf_path := '/tmp/thermo_book.pdf'
	other_path := '/tmp/fluid_book.pdf'
	p1_body := 'Introduction to closed system energy balance and air properties.'
	p674_body := 'Example 12.6: The 1 kg sample of moist air is taken as the closed system. The system pressure remains constant at 1 bar.'
	full_body := '${p1_body}\n${p674_body}'
	pdf_entry := domain.FileEntry{
		path: pdf_path
		is_dir: false
		mtime: 1_760_000_000
		size: 500_000
	}
	other_entry := domain.FileEntry{
		path: other_path
		is_dir: false
		mtime: 1_760_000_000
		size: 500_000
	}
	pdf_tw := domain.extract_doc_terms(pdf_path, 'thermo_book', full_body)
	repo.upsert_document(&pdf_entry, 'thermo_book', full_body, true, pdf_tw) or { panic(err) }
	repo.replace_pdf_pages(pdf_path, [
		fs.ExtractedPage{ page_no: 1, body: p1_body },
		fs.ExtractedPage{ page_no: 674, body: p674_body },
	], 'hash1') or { panic(err) }

	other_body := 'Pressure of trapped air in enclosure B with closed tank at 1 bar. Entopy gradient in polor flow.'
	other_tw := domain.extract_doc_terms(other_path, 'fluid_book', other_body)
	repo.upsert_document(&other_entry, 'fluid_book', other_body, true, other_tw) or { panic(err) }
	repo.replace_pdf_pages(other_path, [
		fs.ExtractedPage{ page_no: 12, body: other_body },
	], 'hash2') or { panic(err) }

	repo.rebuild_sparse_index_if_needed(true) or { panic(err) }

	// 1. Deep PDF phrase bonus should rank thermo_book #1 and pinpoint p.674.
	hits := repo.search('The 1 kg sample of moist air is taken as the closed system. The system pressure remains constant at 1 bar.',
		5, 'all') or { panic(err) }
	assert hits.len >= 1
	assert hits[0].path == pdf_path
	assert hits[0].page == 674
	assert hits[0].phrase
	assert hits[0].snippet.contains('moist air is taken as the closed system')

	// 2. OCR typo trigram match ("Entopy" matched by "entropy").
	typo_hits := repo.search('entopy', 5, 'all') or { panic(err) }
	assert typo_hits.len >= 1
	assert typo_hits[0].path == other_path

	// 3. MaxSim multi-chunk embedding deduplication & stale chunk cleanup.
	v_page1 := [f32(1.0), 0.0, 0.0, 0.0]
	v_page674 := [f32(0.0), 1.0, 0.0, 0.0]
	repo.replace_text_embeddings(pdf_path, ml.text_model_id, 'text', [
		domain.EmbeddedChunk{ chunk_index: 0, page_no: 1, snippet: 'page 1 intro', vector: v_page1 },
		domain.EmbeddedChunk{ chunk_index: 1, page_no: 674, snippet: 'moist air closed system', vector: v_page674 },
	], 'hash1') or { panic(err) }

	sem := repo.semantic_search(v_page674, ml.text_model_id, 'text', 5) or { panic(err) }
	assert sem.len == 1
	assert sem[0].path == pdf_path
	assert sem[0].page == 674
	assert sem[0].snippet == 'moist air closed system'
	assert sem[0].score > 0.99

	// Replace with fewer chunks — stale chunk_index 1 must be deleted.
	repo.replace_text_embeddings(pdf_path, ml.text_model_id, 'text', [
		domain.EmbeddedChunk{ chunk_index: 0, page_no: 1, snippet: 'only page 1', vector: v_page1 },
	], 'hash1b') or { panic(err) }
	sem_after := repo.semantic_search(v_page674, ml.text_model_id, 'text', 5) or { panic(err) }
	assert sem_after.len == 0

	// 4. Score-aware RRF preserves phrase hit above generic rank.
	ch_lex := [hits[0]]
	ch_vec := [
		domain.SearchHit{ path: other_path, name: 'fluid_book.pdf', source: 'pdf', score: 0.70, has_explain: true, explain: domain.ScoreBreakdown{ dense_vector_sim: 0.70, channels: ['vector:text'] } },
		domain.SearchHit{ path: pdf_path, name: 'thermo_book.pdf', source: 'pdf', page: 674, score: 0.72, has_explain: true, explain: domain.ScoreBreakdown{ dense_vector_sim: 0.72, channels: ['vector:text'] } },
	]
	fused := app.reciprocal_rank_fusion([ch_lex, ch_vec], 5)
	assert fused.len == 2
	assert fused[0].path == pdf_path
}
