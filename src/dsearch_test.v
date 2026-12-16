module main

import compress.szip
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
	for w in ['moist', 'air', 'closed', 'system', 'bar'] {
		assert w in toks
	}
	for sw in ['the', 'of', 'is', 'as', 'at'] {
		assert sw !in toks
	}
	math_toks := domain.tokenize_content('Compute ∫ sin(θ) + π * x² dx')
	for w in ['integral', 'theta', 'pi', 'x'] {
		assert w in math_toks
	}
}

fn test_query_filters() {
	p := domain.parse_query('type:pdf in:MECE after:2025-01-01 moist air closed system')
	assert p.text == 'moist air closed system'
	assert !p.allows_images()
	assert p.matches_file('/home/u/MECE 312/thermo.pdf', 'pdf', 1_760_000_000)
	assert !p.matches_file('/home/u/MECE 312/photo.png', 'image', 1_760_000_000)
	assert !p.matches_file('/home/u/HIST 101/thermo.pdf', 'pdf', 1_760_000_000)
	assert domain.parse_query('sunset beach').allows_images()
}

fn test_ranker_smooth_bm25_and_similarity() {
	b_low := domain.compute_lexical_breakdown(10.0, true, true, 5.0, 1.0, 0.0)
	b_high := domain.compute_lexical_breakdown(30.0, true, true, 5.0, 1.0, 0.0)
	assert b_high.bm25_points > b_low.bm25_points
	assert b_high.bm25_points < 600.0
	assert domain.fuzzy_token_similarity('entropy', 'entopy') >= 0.78
	assert domain.fuzzy_token_similarity('polar', 'polor') >= 0.78
	assert domain.fuzzy_token_similarity('entropy', 'banana') < 0.5
}

fn make_box(text string, x0 f64, y0 f64, x1 f64, y1 f64) domain.OcrBox {
	return domain.OcrBox{
		text:    text
		score:   0.99
		box_pts: [[x0, y0]!, [x1, y0]!, [x1, y1]!, [x0, y1]!]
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
	for i, b in [u8(0x89), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] {
		bytes[i] = b
	}
	bytes[18], bytes[19] = 0x02, 0x80 // 640
	bytes[22], bytes[23] = 0x01, 0xE0 // 480
	os.write_file_array(png_path, bytes) or { panic(err) }

	dims := fs.get_image_dimensions(png_path) or { panic('failed to read PNG dims') }
	assert dims.width == 640
	assert dims.height == 480

	scanned := fs.new_scanner([dir], [], [], false).scan(4, 100)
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
		images:    s.indexing.images
		notes:     s.indexing.notes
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

	pages := [
		fs.ExtractedPage{ page_no: 1, body: 'Chapter 1: Introduction to fluid mechanics.' },
		fs.ExtractedPage{ page_no: 2, body: 'Chapter 2: Bernoulli equation along a streamline.' },
	]
	pchunks := ml.chunk_paged_text(pages)
	assert pchunks.len == 2
	assert pchunks[0].page_no == 1
	assert pchunks[1].page_no == 2
}

fn test_sqlite_maxsim_deep_pdf_phrase_and_trigram() {
	dir := make_temp_dir('db')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut repo := store.open_repo(os.join_path(dir, 'index.db')) or { panic(err) }
	defer {
		repo.close()
	}

	pdf_path := '/tmp/thermo_book.pdf'
	other_path := '/tmp/fluid_book.pdf'
	p1_body := 'Introduction to closed system energy balance and air properties.'
	p674_body := 'Example 12.6: The 1 kg sample of moist air is taken as the closed system. The system pressure remains constant at 1 bar.'
	pdf_entry := domain.FileEntry{ path: pdf_path, mtime: 1_760_000_000, size: 500_000 }
	other_entry := domain.FileEntry{ path: other_path, mtime: 1_760_000_000, size: 500_000 }
	repo.upsert_document(&pdf_entry, 'thermo_book', '', true, 'hash1') or { panic(err) }
	repo.replace_pdf_pages(pdf_path, [
		fs.ExtractedPage{ page_no: 1, body: p1_body },
		fs.ExtractedPage{ page_no: 674, body: p674_body },
	], 'hash1') or { panic(err) }

	other_body := 'Pressure of trapped air in enclosure B with closed tank at 1 bar. Entopy gradient in polor flow.'
	repo.upsert_document(&other_entry, 'fluid_book', '', true, 'hash2') or { panic(err) }
	repo.replace_pdf_pages(other_path, [fs.ExtractedPage{ page_no: 12, body: other_body }], 'hash2') or {
		panic(err)
	}

	// 1. Deep PDF phrase bonus should rank thermo_book #1 and pinpoint p.674.
	hits := repo.search('The 1 kg sample of moist air is taken as the closed system. The system pressure remains constant at 1 bar.',
		5, 'all') or { panic(err) }
	assert hits.len >= 1
	assert hits[0].path == pdf_path
	assert hits[0].page == 674
	assert hits[0].phrase
	assert hits[0].snippet.contains('moist air is taken as the closed system')

	// 2. OCR typo trigram match ("Entopy" matched by "entropy").
	typo_hits := repo.search('entropy', 5, 'all') or { panic(err) }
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

	repo.replace_text_embeddings(pdf_path, ml.text_model_id, 'text', [
		domain.EmbeddedChunk{ chunk_index: 0, page_no: 1, snippet: 'only page 1', vector: v_page1 },
	], 'hash1b') or { panic(err) }
	assert (repo.semantic_search(v_page674, ml.text_model_id, 'text', 5) or { panic(err) }).len == 0

	// 4. Score-aware RRF preserves phrase hit above generic rank.
	fused := app.reciprocal_rank_fusion([
		[hits[0]],
		[
			domain.SearchHit{ path: other_path, name: 'fluid_book.pdf', source: 'pdf', score: 0.70, has_explain: true, explain: domain.ScoreBreakdown{ dense_vector_sim: 0.70, channels: ['vector:text'] } },
			domain.SearchHit{ path: pdf_path, name: 'thermo_book.pdf', source: 'pdf', page: 674, score: 0.72, has_explain: true, explain: domain.ScoreBreakdown{ dense_vector_sim: 0.72, channels: ['vector:text'] } },
		],
	], 5)
	assert fused.len == 2
	assert fused[0].path == pdf_path
}

fn test_sqlite_orm_repository_operations() {
	dir := make_temp_dir('orm_ops')
	defer {
		os.rmdir_all(dir) or {}
	}
	db_path := os.join_path(dir, 'index.db')
	mut repo := store.open_repo(db_path) or { panic(err) }
	defer {
		repo.close()
	}

	assert repo.db.q_int('PRAGMA user_version;') or { 0 } == store.schema_version
	assert repo.db.q_string('PRAGMA quick_check;') or { '' } == 'ok'

	doc_a, doc_b, img_a := '/tmp/docs/alpha.txt', '/tmp/docs/sub/beta.txt', '/tmp/docs/photo.png'
	repo.upsert_document(&domain.FileEntry{ path: doc_a, mtime: 1000, size: 120, dev: 7, ino: 42 },
		'alpha', 'quantum mechanics ∫ sin(θ) lecture notes', true, 'hash_v1') or { panic(err) }
	repo.upsert_document(&domain.FileEntry{ path: doc_b, mtime: 2000, size: 240, dev: 7, ino: 43 },
		'beta', 'linear algebra eigenvalues', true, 'hash_b') or { panic(err) }
	repo.upsert_document(&domain.FileEntry{ path: img_a, mtime: 3000, size: 4096, dev: 7, ino: 44 },
		'photo', 'sunset over lake', true, 'hash_img') or { panic(err) }

	// Unicode math symbol search works via appended ASCII aliases!
	math_hits := repo.search('∫ θ', 5, 'content') or { panic(err) }
	assert math_hits.len == 1 && math_hits[0].path == doc_a

	assert repo.find_by_inode(7, 42) or { panic(err) } == doc_a
	assert repo.find_by_inode(7, 9999) or { panic(err) } == ''

	recs := repo.load_file_records() or { panic(err) }
	assert recs.len == 3 && recs[doc_a].mtime == 1000 && recs[doc_a].size == 120 && recs[doc_a].has_body

	recent := repo.list_recent_files(2) or { panic(err) }
	assert recent.len == 2 && recent[0].path == img_a && recent[1].path == doc_b

	repo.upsert_content_hash(doc_a, 'hash_v2', 125, 1005) or { panic(err) }
	assert (repo.load_file_records() or { panic(err) })[doc_a].content_hash == 'hash_v2'

	repo.upsert_image_cache(&domain.CachedImage{ path: img_a, mtime: 3000, size: 4096, ocr_text: 'Lakefront Boardwalk Sign' }) or {
		panic(err)
	}
	assert (repo.load_image_cache() or { panic(err) })[img_a].ocr_text == 'Lakefront Boardwalk Sign'

	clip_vec := [f32(0.0), 0.0, 1.0, 0.0]
	repo.upsert_embedding(img_a, 'clip-test', 'clip', clip_vec, 'imghash1') or { panic(err) }
	assert repo.has_embedding(img_a, 'clip-test', 'clip') or { panic(err) }
	assert !(repo.has_embedding(doc_a, 'clip-test', 'clip') or { panic(err) })
	assert (repo.load_embedded_paths('clip-test', 'clip') or { panic(err) })[img_a]
	assert repo.db.q_string("SELECT typeof(vector) FROM embedding_vectors WHERE path = '${img_a}' LIMIT 1") or { '' } == 'blob'
	// SQ8 int8 quantization: 4 bytes scale + 4 dims = 8 bytes (vs 16 bytes for f32).
	assert repo.db.q_int("SELECT length(vector) FROM embedding_vectors WHERE path = '${img_a}' LIMIT 1") or { 0 } == 8

	clip_hits := repo.semantic_search(clip_vec, 'clip-test', 'clip', 5) or { panic(err) }
	assert clip_hits.len == 1 && clip_hits[0].path == img_a && clip_hits[0].snippet == 'Lakefront Boardwalk Sign'

	batch := repo.load_embedding_batch('', 2) or { panic(err) }
	assert batch.len == 2 && batch[0].path == doc_a && batch[0].hash == 'hash_v2'

	repo.touch_file_mtime(img_a, 9999) or { panic(err) }
	assert (repo.load_file_records() or { panic(err) })[img_a].mtime == 9999
	assert (repo.load_image_cache() or { panic(err) })[img_a].mtime == 9999

	// Model job queue lifecycle.
	repo.enqueue_model_job(doc_a, 'pdf_pages') or { panic(err) }
	assert repo.model_job_pending(doc_a, 'pdf_pages') or { panic(err) }
	assert (repo.load_pending_job_paths('pdf_pages') or { panic(err) })[doc_a]
	assert repo.claim_model_job(doc_a, 'pdf_pages') or { panic(err) }
	assert (repo.recover_interrupted_jobs() or { panic(err) }) == 1
	// ensure_model_job must not reset attempts on an already queued job.
	repo.ensure_model_job(doc_a, 'pdf_pages') or { panic(err) }
	assert repo.claim_model_job(doc_a, 'pdf_pages') or { panic(err) }
	repo.fail_model_job(doc_a, 'pdf_pages') or { panic(err) }
	assert repo.model_job_pending(doc_a, 'pdf_pages') or { panic(err) }
	repo.ensure_model_job(doc_a, 'pdf_pages') or { panic(err) }
	assert repo.claim_model_job(doc_a, 'pdf_pages') or { panic(err) }
	repo.fail_model_job(doc_a, 'pdf_pages') or { panic(err) }
	assert !(repo.model_job_pending(doc_a, 'pdf_pages') or { panic(err) })
	assert (repo.load_failed_job_paths('pdf_pages') or { panic(err) })[doc_a]
	assert !(repo.claim_model_job(doc_a, 'pdf_pages') or { panic(err) })
	repo.enqueue_model_job(doc_a, 'pdf_pages') or { panic(err) }
	assert repo.claim_model_job(doc_a, 'pdf_pages') or { panic(err) }
	repo.complete_model_job(doc_a, 'pdf_pages') or { panic(err) }
	assert !(repo.model_job_pending(doc_a, 'pdf_pages') or { panic(err) })

	// Pending work summary & job deletion.
	repo.ensure_model_job(img_a, 'image_ocr') or { panic(err) }
	pw := store.query_pending_work(db_path, 'minilm-test')
	assert pw.pdf_pending == 0 && pw.image_pending == 1
	repo.delete_model_job(img_a, 'image_ocr') or { panic(err) }
	assert store.query_pending_work(db_path, 'minilm-test').image_pending == 0

	st := repo.stats() or { panic(err) }
	assert st.indexed_files == 3 && st.indexed_images == 1 && st.ocr_images == 1

	doc_a_new := '/tmp/docs/alpha_renamed.txt'
	assert (repo.rename_path(doc_a, doc_a_new, false) or { panic(err) }) == 1
	assert (repo.load_file_records() or { panic(err) })[doc_a_new].mtime == -1
	assert (repo.load_file_records() or { panic(err) })[doc_a_new].content_hash == 'hash_v2'

	assert (repo.rename_path('/tmp/docs/sub', '/tmp/docs/sub_moved', true) or { panic(err) }) == 1
	moved_b := '/tmp/docs/sub_moved/beta.txt'
	assert (repo.all_indexed_paths() or { panic(err) }).any(it.path == moved_b)

	repo.remove_paths([doc_a_new, img_a, moved_b]) or { panic(err) }
	assert (repo.all_indexed_paths() or { panic(err) }).len == 0
}
