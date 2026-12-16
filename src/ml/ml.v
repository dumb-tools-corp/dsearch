module ml

import domain
import fs

#flag -I@VMODROOT/cpp
#flag @VMODROOT/cpp/libdsearch_ml.a
#flag -lstdc++
#flag -ldl
#flag -lpthread
#flag -lm
#include "ml_ffi.h"

pub const text_model_id = 'all-minilm-l6-v2-q'
pub const clip_model_id = 'clip-vit-b32'
pub const chunk_target_chars = 1_200
pub const chunk_overlap_chars = 150
pub const max_chunks_per_doc = 4_096

struct C.DsearchMlCtx {}

struct C.DsearchOcrBoxC {
	x0    f64
	y0    f64
	x1    f64
	y1    f64
	x2    f64
	y2    f64
	x3    f64
	y3    f64
	score f64
	text  &char
}

struct C.DsearchOcrResultC {
	boxes &C.DsearchOcrBoxC
	count u64
	error &char
}

fn C.dsearch_ml_new(models_dir &char, ocr_printed_dir &char, ocr_handwriting_dir &char, threads int) &C.DsearchMlCtx
fn C.dsearch_ml_free(ctx &C.DsearchMlCtx)
fn C.dsearch_ml_embed_text(ctx &C.DsearchMlCtx, text &char, out_vec &f32, max_dims int, err_buf &char, err_cap int) int
fn C.dsearch_ml_embed_text_batch(ctx &C.DsearchMlCtx, texts &&char, count int, out_vecs &f32, max_dims int, err_buf &char, err_cap int) int
fn C.dsearch_ml_embed_clip_text(ctx &C.DsearchMlCtx, text &char, out_vec &f32, max_dims int, err_buf &char, err_cap int) int
fn C.dsearch_ml_embed_clip_image(ctx &C.DsearchMlCtx, image_path &char, out_vec &f32, max_dims int, err_buf &char, err_cap int) int
fn C.dsearch_ml_ocr_boxes(ctx &C.DsearchMlCtx, image_path &char, handwriting int) C.DsearchOcrResultC
fn C.dsearch_ml_free_ocr_result(res &C.DsearchOcrResultC)
fn C.dsearch_ml_caption_image(ctx &C.DsearchMlCtx, image_path &char, out_buf &char, out_cap int, err_buf &char, err_cap int) int
fn C.dsearch_ml_force_unload_all(ctx &C.DsearchMlCtx) int
fn C.dsearch_ml_force_unload_embeddings(ctx &C.DsearchMlCtx) int
fn C.dsearch_ml_force_unload_ocr(ctx &C.DsearchMlCtx) int

pub struct ChunkInput {
pub:
	page_no int
	text    string
}

@[inline]
fn utf8_floor_boundary(s string, pos int) int {
	mut p := if pos > s.len { s.len } else if pos < 0 { 0 } else { pos }
	for p > 0 && p < s.len && (s[p] & 0xc0) == 0x80 {
		p--
	}
	return p
}

@[inline]
fn utf8_ceil_boundary(s string, pos int) int {
	mut p := if pos > s.len { s.len } else if pos < 0 { 0 } else { pos }
	for p < s.len && (s[p] & 0xc0) == 0x80 {
		p++
	}
	return p
}

@[inline]
fn is_ascii_ws(b u8) bool {
	return b == ` ` || b == `\t` || b == `\n` || b == `\r`
}

fn find_break_point_bytes(s string, start int, hard_end int) int {
	min_break := utf8_ceil_boundary(s, start + (hard_end - start) * 3 / 4)
	for i := hard_end - 1; i > min_break; i-- {
		if s[i - 1] == `\n` && s[i] == `\n` {
			return i + 1
		}
	}
	for i := hard_end - 1; i >= min_break; i-- {
		if s[i] == `\n` {
			return i + 1
		}
	}
	for i := hard_end - 2; i >= min_break; i-- {
		if (s[i] == `.` || s[i] == `?` || s[i] == `!`) && is_ascii_ws(s[i + 1]) {
			return i + 1
		}
	}
	for i := hard_end - 1; i >= min_break; i-- {
		if is_ascii_ws(s[i]) {
			return i
		}
	}
	return hard_end
}

@[manualfree]
pub fn split_with_overlap(text string, target_chars int, overlap_chars int, max_chunks int) []string {
	trimmed := text.trim_space()
	if trimmed.len == 0 || max_chunks <= 0 {
		return []string{}
	}
	if trimmed.len <= target_chars {
		return [trimmed]
	}
	est := trimmed.len / (if target_chars > overlap_chars { target_chars - overlap_chars } else { 1 }) + 1
	init_cap := if est < max_chunks { est } else { max_chunks }
	mut out := []string{cap: init_cap}
	mut start := 0
	for start < trimmed.len && out.len < max_chunks {
		hard_end := if start + target_chars < trimmed.len {
			utf8_floor_boundary(trimmed, start + target_chars)
		} else {
			trimmed.len
		}
		end := if hard_end <= start {
			utf8_ceil_boundary(trimmed, start + 1)
		} else if hard_end == trimmed.len {
			hard_end
		} else {
			find_break_point_bytes(trimmed, start, hard_end)
		}
		piece := trimmed[start..end].trim_space()
		if piece.len > 0 {
			out << piece
		}
		if end >= trimmed.len {
			break
		}
		next_raw := if end > overlap_chars { end - overlap_chars } else { 0 }
		next_start := utf8_ceil_boundary(trimmed, next_raw)
		start = if next_start <= start { end } else { next_start }
		for start < trimmed.len && is_ascii_ws(trimmed[start]) {
			start++
		}
	}
	return out
}

pub fn chunk_plain_text(text string) []ChunkInput {
	return split_with_overlap(text, chunk_target_chars, chunk_overlap_chars, max_chunks_per_doc).map(ChunkInput{
		text: it
	})
}

pub fn chunk_paged_text(pages []fs.ExtractedPage) []ChunkInput {
	mut out := []ChunkInput{}
	for pg in pages {
		rem := max_chunks_per_doc - out.len
		if rem <= 0 {
			break
		}
		for p in split_with_overlap(pg.body, chunk_target_chars, chunk_overlap_chars, rem) {
			out << ChunkInput{
				page_no: pg.page_no
				text:    p
			}
		}
	}
	return out
}

@[heap]
pub struct MlEngine {
mut:
	ctx &C.DsearchMlCtx = unsafe { nil }
}

pub fn new_ml_engine(models_dir string, ocr_printed string, ocr_handwriting string, threads int) MlEngine {
	return MlEngine{
		ctx: C.dsearch_ml_new(&char(models_dir.str), &char(ocr_printed.str), &char(ocr_handwriting.str),
			threads)
	}
}

pub fn (mut e MlEngine) free() {
	if e.ctx != unsafe { nil } {
		C.dsearch_ml_free(e.ctx)
		e.ctx = unsafe { nil }
	}
}

fn finish_embed(dims int, buf []f32, err_buf []u8) ![]f32 {
	if dims <= 0 {
		return error(unsafe { cstring_to_vstring(&char(err_buf.data)) })
	}
	return buf[..dims].clone()
}

pub fn (e &MlEngine) embed_document(text string) ![]f32 {
	trimmed := text.trim_space()
	if trimmed.len == 0 {
		return error('cannot embed an empty document')
	}
	input := domain.take_runes(trimmed, chunk_target_chars)
	mut buf := []f32{len: 1024}
	mut err_buf := []u8{len: 512}
	return finish_embed(C.dsearch_ml_embed_text(e.ctx, &char(input.str), buf.data, buf.len,
		&char(err_buf.data), err_buf.len), buf, err_buf)
}

@[manualfree]
pub fn (e &MlEngine) embed_document_chunks(chunks []ChunkInput) ![]domain.EmbeddedChunk {
	mut inputs := []string{cap: chunks.len}
	mut page_nos := []int{cap: chunks.len}
	for ch in chunks {
		trimmed := ch.text.trim_space()
		if trimmed.len == 0 {
			continue
		}
		inputs << domain.take_runes(trimmed, chunk_target_chars)
		page_nos << ch.page_no
	}
	if inputs.len == 0 {
		return error('cannot embed an empty document')
	}
	if inputs.len == 1 {
		vec := e.embed_document(inputs[0])!
		return [
			domain.EmbeddedChunk{
				chunk_index: 0
				page_no:     page_nos[0]
				snippet:     domain.take_runes(inputs[0], 240)
				vector:      vec
			},
		]
	}
	max_dims := 512
	mut ptrs := []&char{len: inputs.len, init: unsafe { nil }}
	for i, s in inputs {
		ptrs[i] = &char(s.str)
	}
	raw_vecs := unsafe { &f32(malloc_noscan(inputs.len * max_dims * int(sizeof(f32)))) }
	if raw_vecs == unsafe { nil } {
		return error('out of memory allocating batch embedding buffer')
	}
	defer {
		unsafe { free(raw_vecs) }
	}
	mut err_buf := [512]u8{}
	dims := C.dsearch_ml_embed_text_batch(e.ctx, ptrs.data, inputs.len, raw_vecs, max_dims,
		&char(&err_buf[0]), 512)
	if dims <= 0 {
		return error(unsafe { cstring_to_vstring(&char(&err_buf[0])) })
	}
	mut out := []domain.EmbeddedChunk{cap: inputs.len}
	for i := 0; i < inputs.len; i++ {
		mut v := []f32{len: dims}
		unsafe {
			vmemcpy(v.data, raw_vecs + i * max_dims, dims * int(sizeof(f32)))
		}
		out << domain.EmbeddedChunk{
			chunk_index: i64(i)
			page_no:     page_nos[i]
			snippet:     domain.take_runes(inputs[i], 240)
			vector:      v
		}
	}
	return out
}

pub fn (e &MlEngine) embed_clip_text(text string) ![]f32 {
	trimmed := text.trim_space()
	if trimmed.len == 0 {
		return error('cannot embed an empty CLIP query')
	}
	input := domain.take_runes(trimmed, 400)
	mut buf := []f32{len: 1024}
	mut err_buf := []u8{len: 512}
	return finish_embed(C.dsearch_ml_embed_clip_text(e.ctx, &char(input.str), buf.data, buf.len,
		&char(err_buf.data), err_buf.len), buf, err_buf)
}

pub fn (e &MlEngine) embed_image(image_path string) ![]f32 {
	mut buf := []f32{len: 1024}
	mut err_buf := []u8{len: 512}
	return finish_embed(C.dsearch_ml_embed_clip_image(e.ctx, &char(image_path.str), buf.data,
		buf.len, &char(err_buf.data), err_buf.len), buf, err_buf)
}

pub fn (e &MlEngine) ocr_boxes(image_path string, handwriting bool) ![]domain.OcrBox {
	mut res := C.dsearch_ml_ocr_boxes(e.ctx, &char(image_path.str), if handwriting { 1 } else { 0 })
	defer {
		C.dsearch_ml_free_ocr_result(&res)
	}
	if res.error != unsafe { nil } {
		return error(unsafe { cstring_to_vstring(res.error) })
	}
	mut out := []domain.OcrBox{cap: int(res.count)}
	for i := u64(0); i < res.count; i++ {
		b := unsafe { res.boxes[i] }
		txt := if b.text != unsafe { nil } { unsafe { cstring_to_vstring(b.text) } } else { '' }
		if txt.trim_space().len == 0 {
			continue
		}
		out << domain.OcrBox{
			box_pts: [[b.x0, b.y0]!, [b.x1, b.y1]!, [b.x2, b.y2]!, [b.x3, b.y3]!]
			text:    txt
			score:   b.score
		}
	}
	return out
}

pub fn (e &MlEngine) caption_image(image_path string) !string {
	if e.ctx == unsafe { nil } {
		return error('ML context is not initialized')
	}
	mut out_buf := []u8{len: 512}
	mut err_buf := []u8{len: 256}
	n := C.dsearch_ml_caption_image(e.ctx, &char(image_path.str), &char(out_buf.data), 512,
		&char(err_buf.data), 256)
	if n < 0 {
		return error(unsafe { cstring_to_vstring(&char(err_buf.data)) })
	}
	return out_buf[..n].bytestr().trim_space()
}

pub fn (e &MlEngine) force_unload_all() int {
	return C.dsearch_ml_force_unload_all(e.ctx)
}

pub fn (e &MlEngine) force_unload_embeddings() int {
	return C.dsearch_ml_force_unload_embeddings(e.ctx)
}

pub fn (e &MlEngine) force_unload_ocr() int {
	return C.dsearch_ml_force_unload_ocr(e.ctx)
}
