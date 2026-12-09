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

fn C.dsearch_ml_new(models_dir &char, ocr_printed_dir &char, ocr_handwriting_dir &char, threads int, idle_timeout_secs u64) &C.DsearchMlCtx
fn C.dsearch_ml_free(ctx &C.DsearchMlCtx)
fn C.dsearch_ml_embed_text(ctx &C.DsearchMlCtx, text &char, out_vec &f32, max_dims int, err_buf &char, err_cap int) int
fn C.dsearch_ml_embed_clip_text(ctx &C.DsearchMlCtx, text &char, out_vec &f32, max_dims int, err_buf &char, err_cap int) int
fn C.dsearch_ml_embed_clip_image(ctx &C.DsearchMlCtx, image_path &char, out_vec &f32, max_dims int, err_buf &char, err_cap int) int
fn C.dsearch_ml_ocr_boxes(ctx &C.DsearchMlCtx, image_path &char, handwriting int) C.DsearchOcrResultC
fn C.dsearch_ml_free_ocr_result(res &C.DsearchOcrResultC)
fn C.dsearch_ml_unload_idle(ctx &C.DsearchMlCtx) int
fn C.dsearch_ml_force_unload_all(ctx &C.DsearchMlCtx) int
fn C.dsearch_ml_force_unload_embeddings(ctx &C.DsearchMlCtx) int
fn C.dsearch_ml_force_unload_ocr(ctx &C.DsearchMlCtx) int

pub struct ChunkInput {
pub:
	page_no int
	text    string
}

fn find_break_point(chars []rune, start int, hard_end int) int {
	min_break := start + (hard_end - start) * 3 / 4
	for i := hard_end - 1; i > min_break; i-- {
		if chars[i - 1] == `\n` && chars[i] == `\n` {
			return i + 1
		}
	}
	for i := hard_end - 1; i >= min_break; i-- {
		if chars[i] == `\n` {
			return i + 1
		}
	}
	for i := hard_end - 2; i >= min_break; i-- {
		if chars[i] in [`.`, `?`, `!`] && chars[i + 1] in [` `, `\t`, `\n`, `\r`] {
			return i + 1
		}
	}
	for i := hard_end - 1; i >= min_break; i-- {
		if chars[i] in [` `, `\t`, `\n`, `\r`] {
			return i
		}
	}
	return hard_end
}

pub fn split_with_overlap(text string, target_chars int, overlap_chars int, max_chunks int) []string {
	trimmed := text.trim_space()
	if trimmed.len == 0 || max_chunks <= 0 {
		return []string{}
	}
	chars := trimmed.runes()
	if chars.len <= target_chars {
		return [trimmed]
	}
	mut out := []string{}
	mut start := 0
	for start < chars.len && out.len < max_chunks {
		hard_end := if start + target_chars < chars.len { start + target_chars } else { chars.len }
		end := if hard_end == chars.len { hard_end } else { find_break_point(chars, start, hard_end) }
		piece := chars[start..end].string().trim_space()
		if piece.len > 0 {
			out << piece
		}
		if end >= chars.len {
			break
		}
		next_start := if end > overlap_chars { end - overlap_chars } else { 0 }
		start = if next_start <= start { end } else { next_start }
		for start < chars.len && chars[start] in [` `, `\t`, `\n`, `\r`] {
			start++
		}
	}
	return out
}

pub fn chunk_plain_text(text string) []ChunkInput {
	parts := split_with_overlap(text, chunk_target_chars, chunk_overlap_chars, max_chunks_per_doc)
	mut out := []ChunkInput{cap: parts.len}
	for p in parts {
		out << ChunkInput{
			page_no: 0
			text: p
		}
	}
	return out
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
				text: p
			}
		}
	}
	return out
}

pub struct MlEngine {
mut:
	ctx &C.DsearchMlCtx = unsafe { nil }
}

pub fn new_ml_engine(models_dir string, ocr_printed string, ocr_handwriting string, threads int, idle_timeout_secs u64) MlEngine {
	return MlEngine{
		ctx: C.dsearch_ml_new(&char(models_dir.str), &char(ocr_printed.str), &char(ocr_handwriting.str),
			threads, idle_timeout_secs)
	}
}

pub fn (mut e MlEngine) free() {
	if e.ctx != unsafe { nil } {
		C.dsearch_ml_free(e.ctx)
		e.ctx = unsafe { nil }
	}
}

pub fn (e &MlEngine) embed_document(text string) ![]f32 {
	trimmed := text.trim_space()
	if trimmed.len == 0 {
		return error('cannot embed an empty document')
	}
	input := domain.take_runes(trimmed, chunk_target_chars)
	mut buf := []f32{len: 1024}
	mut err_buf := []u8{len: 512}
	dims := C.dsearch_ml_embed_text(e.ctx, &char(input.str), buf.data, buf.len, &char(err_buf.data),
		err_buf.len)
	if dims <= 0 {
		return error(unsafe { cstring_to_vstring(&char(err_buf.data)) })
	}
	return buf[..dims].clone()
}

pub fn (e &MlEngine) embed_document_chunks(chunks []ChunkInput) ![]domain.EmbeddedChunk {
	mut out := []domain.EmbeddedChunk{cap: chunks.len}
	mut idx := i64(0)
	for ch in chunks {
		trimmed := ch.text.trim_space()
		if trimmed.len == 0 {
			continue
		}
		vec := e.embed_document(trimmed)!
		out << domain.EmbeddedChunk{
			chunk_index: idx
			page_no: ch.page_no
			snippet: domain.take_runes(trimmed, 240)
			vector: vec
		}
		idx++
	}
	if out.len == 0 {
		return error('cannot embed an empty document')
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
	dims := C.dsearch_ml_embed_clip_text(e.ctx, &char(input.str), buf.data, buf.len, &char(err_buf.data),
		err_buf.len)
	if dims <= 0 {
		return error(unsafe { cstring_to_vstring(&char(err_buf.data)) })
	}
	return buf[..dims].clone()
}

pub fn (e &MlEngine) embed_image(image_path string) ![]f32 {
	mut buf := []f32{len: 1024}
	mut err_buf := []u8{len: 512}
	dims := C.dsearch_ml_embed_clip_image(e.ctx, &char(image_path.str), buf.data, buf.len,
		&char(err_buf.data), err_buf.len)
	if dims <= 0 {
		return error(unsafe { cstring_to_vstring(&char(err_buf.data)) })
	}
	return buf[..dims].clone()
}

pub fn (e &MlEngine) ocr_boxes(image_path string, handwriting bool) ![]domain.OcrBox {
	hw := if handwriting { 1 } else { 0 }
	mut res := C.dsearch_ml_ocr_boxes(e.ctx, &char(image_path.str), hw)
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
			text: txt
			score: b.score
		}
	}
	return out
}

pub fn (e &MlEngine) batch_ocr_text(paths []string) map[string]string {
	mut out := map[string]string{}
	for p in paths {
		if boxes := e.ocr_boxes(p, false) {
			mut lines := []string{cap: boxes.len}
			for b in boxes {
				lines << b.text
			}
			out[p] = lines.join('\n')
		}
	}
	return out
}

pub fn (e &MlEngine) unload_idle() int {
	return C.dsearch_ml_unload_idle(e.ctx)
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
