module fs

import encoding.binary
import os

#flag -lzstd
#flag -llzma
#include <zstd.h>
#include <lzma.h>

@[typedef]
struct C.ZSTD_inBuffer {
	src  voidptr
	size u64
	pos  u64
}

@[typedef]
struct C.ZSTD_outBuffer {
	dst  voidptr
	size u64
	pos  u64
}

fn C.ZSTD_createDStream() voidptr
fn C.ZSTD_freeDStream(zds voidptr) u64
fn C.ZSTD_decompressStream(zds voidptr, output &C.ZSTD_outBuffer, input &C.ZSTD_inBuffer) u64
fn C.ZSTD_isError(code u64) u32
fn C.lzma_stream_buffer_decode(memlimit &u64, flags u32, allocator voidptr, in_buf &u8, in_pos &u64, in_size u64, out_buf &u8, out_pos &u64, out_size u64) int

const zim_max_cluster_bytes = 32 * 1024 * 1024

struct ZimArticleRef {
	cluster_idx u32
	blob_idx    u32
	title       string
	is_html     bool
}

fn decompress_zstd(src []u8, max_out int) ?[]u8 {
	zds := C.ZSTD_createDStream()
	if zds == unsafe { nil } {
		return none
	}
	defer {
		C.ZSTD_freeDStream(zds)
	}
	mut out := []u8{len: 262_144}
	mut in_buf := C.ZSTD_inBuffer{
		src:  src.data
		size: u64(src.len)
		pos:  0
	}
	mut total := u64(0)
	for in_buf.pos < in_buf.size {
		if int(total) >= out.len {
			if out.len >= max_out {
				break
			}
			unsafe {
				out.grow_len(if out.len * 2 < max_out { out.len } else { max_out - out.len })
			}
		}
		mut out_buf := C.ZSTD_outBuffer{
			dst:  unsafe { &u8(out.data) + total }
			size: u64(out.len) - total
			pos:  0
		}
		ret := C.ZSTD_decompressStream(zds, &out_buf, &in_buf)
		if C.ZSTD_isError(ret) != 0 {
			return none
		}
		total += out_buf.pos
		if ret == 0 {
			break
		}
	}
	return out[..int(total)]
}

fn decompress_lzma2(src []u8, max_out int) ?[]u8 {
	mut out := []u8{len: if 4 * 1024 * 1024 < max_out { 4 * 1024 * 1024 } else { max_out }}
	mut memlimit := u64(256 * 1024 * 1024)
	mut in_pos, mut out_pos := u64(0), u64(0)
	rc := C.lzma_stream_buffer_decode(&memlimit, 0, unsafe { nil }, src.data, &in_pos, u64(src.len),
		out.data, &out_pos, u64(out.len))
	return if rc == 0 { out[..int(out_pos)] } else { none }
}

fn read_at(mut f os.File, offset u64, size int) ?[]u8 {
	mut buf := []u8{len: size}
	n := f.read_bytes_into(offset, mut buf) or { return none }
	return if n > 0 { buf[..n] } else { none }
}

// Native OpenZIM v5/v6 article extractor (supports uncompressed, LZMA2, and Zstd clusters).
pub fn extract_zim_pages(path string, max_pages int) []ExtractedPage {
	mut f := os.open(path) or { return [] }
	defer {
		f.close()
	}
	file_size := os.file_size(path)
	hdr := read_at(mut f, 0, 80) or { return [] }
	if hdr.len < 80 || binary.little_endian_u32(hdr[0..4]) != 0x044d495a {
		return []
	}
	article_count := binary.little_endian_u32(hdr[24..28])
	cluster_count := binary.little_endian_u32(hdr[28..32])
	url_ptr_pos := binary.little_endian_u64(hdr[32..40])
	cluster_ptr_pos := binary.little_endian_u64(hdr[48..56])
	mime_list_pos := binary.little_endian_u64(hdr[56..64])
	if article_count == 0 || cluster_count == 0 {
		return []
	}

	// 1. Parse NUL-separated MIME table (e.g., "text/html", "text/plain").
	mime_raw := read_at(mut f, mime_list_pos, 4096) or { return [] }
	mut mimes := []string{}
	mut mi := 0
	for mi < mime_raw.len {
		if mime_raw[mi] == 0 {
			break
		}
		mut end := mi
		for end < mime_raw.len && mime_raw[end] != 0 {
			end++
		}
		mimes << mime_raw[mi..end].bytestr().to_lower()
		mi = end + 1
	}

	// 2. Scan directory entries up to max_pages text/html articles.
	lim := if max_pages < 1 { 2000 } else { max_pages }
	mut by_cluster := map[u32][]ZimArticleRef{}
	mut found := 0
	max_scan := if article_count < u32(lim * 8) { article_count } else { u32(lim * 8) }
	for idx := u32(0); idx < max_scan && found < lim; idx++ {
		ptr_bytes := read_at(mut f, url_ptr_pos + u64(idx) * 8, 8) or { break }
		if ptr_bytes.len < 8 {
			break
		}
		dir_pos := binary.little_endian_u64(ptr_bytes)
		ent := read_at(mut f, dir_pos, 256) or { continue }
		if ent.len < 16 {
			continue
		}
		mime_idx := binary.little_endian_u16(ent[0..2])
		if mime_idx >= 0xfff0 || int(mime_idx) >= mimes.len {
			continue
		}
		mt := mimes[mime_idx]
		is_html := mt.starts_with('text/html')
		if !is_html && !mt.starts_with('text/plain') {
			continue
		}
		ns := ent[3]
		if ns !in [u8(`A`), `C`] {
			continue
		}
		c_idx := binary.little_endian_u32(ent[8..12])
		b_idx := binary.little_endian_u32(ent[12..16])
		if c_idx >= cluster_count {
			continue
		}
		// Extract URL & Title (NUL-terminated strings starting at byte 16).
		mut p := 16
		for p < ent.len && ent[p] != 0 {
			p++
		}
		url_str := ent[16..p].bytestr()
		p++
		mut t_end := p
		for t_end < ent.len && ent[t_end] != 0 {
			t_end++
		}
		title := if t_end > p { ent[p..t_end].bytestr() } else { url_str }
		by_cluster[c_idx] << ZimArticleRef{
			cluster_idx: c_idx
			blob_idx:    b_idx
			title:       title
			is_html:     is_html
		}
		found++
	}

	// 3. Decompress each referenced cluster once and extract its article blobs.
	mut pages := []ExtractedPage{cap: found}
	mut page_no := 0
	for c_idx, refs in by_cluster {
		c_ptr_bytes := read_at(mut f, cluster_ptr_pos + u64(c_idx) * 8, 16) or { continue }
		if c_ptr_bytes.len < 8 {
			continue
		}
		c_start := binary.little_endian_u64(c_ptr_bytes[0..8])
		c_end := if c_idx + 1 < cluster_count && c_ptr_bytes.len >= 16 {
			binary.little_endian_u64(c_ptr_bytes[8..16])
		} else {
			file_size
		}
		if c_end <= c_start + 1 || c_end - c_start > u64(zim_max_cluster_bytes) {
			continue
		}
		raw_cluster := read_at(mut f, c_start, int(c_end - c_start)) or { continue }
		if raw_cluster.len < 2 {
			continue
		}
		info_byte := raw_cluster[0]
		comp := info_byte & 0x0f
		extended := (info_byte & 0x10) != 0
		payload := raw_cluster[1..]
		data := match comp {
			0, 1 { payload }
			4 { decompress_lzma2(payload, zim_max_cluster_bytes) or { continue } }
			5 { decompress_zstd(payload, zim_max_cluster_bytes) or { continue } }
			else { continue }
		}
		off_sz := if extended { 8 } else { 4 }
		for r in refs {
			o0_pos := int(r.blob_idx) * off_sz
			o1_pos := o0_pos + off_sz
			if o1_pos + off_sz > data.len {
				continue
			}
			b0 := if extended { int(binary.little_endian_u64(data[o0_pos..o0_pos + 8])) } else { int(binary.little_endian_u32(data[o0_pos..o0_pos + 4])) }
			b1 := if extended { int(binary.little_endian_u64(data[o1_pos..o1_pos + 8])) } else { int(binary.little_endian_u32(data[o1_pos..o1_pos + 4])) }
			if b0 < 0 || b1 <= b0 || b1 > data.len {
				continue
			}
			body := if r.is_html { extract_html_text(data[b0..b1]) } else { data[b0..b1].bytestr().trim_space() }
			if body.len == 0 {
				continue
			}
			page_no++
			pages << ExtractedPage{
				page_no: page_no
				body:    if r.title.len > 0 { '${r.title}\n${body}' } else { body }
			}
		}
	}
	return pages
}
