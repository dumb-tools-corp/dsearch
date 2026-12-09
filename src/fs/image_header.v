module fs

import os

pub struct ImageDims {
pub:
	width  u32
	height u32
}

// Zero-dependency binary header parser for PNG, GIF, WEBP, and JPEG dimensions.
pub fn get_image_dimensions(path string) ?ImageDims {
	mut f := os.open(path) or { return none }
	defer {
		f.close()
	}
	mut head := []u8{len: 32}
	n := f.read(mut head) or { return none }
	if n < 16 {
		return none
	}

	// PNG
	if n >= 24 && head[0] == 0x89 && head[1] == `P` && head[2] == `N` && head[3] == `G`
		&& head[4] == 0x0d && head[5] == 0x0a && head[6] == 0x1a && head[7] == 0x0a {
		w := (u32(head[16]) << 24) | (u32(head[17]) << 16) | (u32(head[18]) << 8) | u32(head[19])
		h := (u32(head[20]) << 24) | (u32(head[21]) << 16) | (u32(head[22]) << 8) | u32(head[23])
		return ImageDims{w, h}
	}

	// GIF
	if head[0] == `G` && head[1] == `I` && head[2] == `F` && head[3] == `8`
		&& (head[4] == `7` || head[4] == `9`) && head[5] == `a` {
		w := u32(head[6]) | (u32(head[7]) << 8)
		h := u32(head[8]) | (u32(head[9]) << 8)
		return ImageDims{w, h}
	}

	// WEBP
	if head[0] == `R` && head[1] == `I` && head[2] == `F` && head[3] == `F` && head[8] == `W`
		&& head[9] == `E` && head[10] == `B` && head[11] == `P` {
		chunk := head[12..16].bytestr()
		if chunk == 'VP8X' && n >= 30 {
			w := 1 + (u32(head[24]) | (u32(head[25]) << 8) | (u32(head[26]) << 16))
			h := 1 + (u32(head[27]) | (u32(head[28]) << 8) | (u32(head[29]) << 16))
			return ImageDims{w, h}
		}
		if chunk == 'VP8 ' && n >= 30 {
			w := (u32(head[26]) | (u32(head[27]) << 8)) & 0x3fff
			h := (u32(head[28]) | (u32(head[29]) << 8)) & 0x3fff
			return ImageDims{w, h}
		}
		if chunk == 'VP8L' && n >= 25 {
			b0 := u32(head[21])
			b1 := u32(head[22])
			b2 := u32(head[23])
			b3 := u32(head[24])
			w := 1 + (((b1 & 0x3f) << 8) | b0)
			h := 1 + (((b3 & 0x0f) << 10) | (b2 << 2) | ((b1 & 0xc0) >> 6))
			return ImageDims{w, h}
		}
	}

	// JPEG
	if head[0] == 0xff && head[1] == 0xd8 {
		f.seek(2, .start) or { return none }
		mut b := []u8{len: 1}
		mut len_buf := []u8{len: 2}
		mut sof := []u8{len: 5}
		for {
			rn := f.read(mut b) or { break }
			if rn == 0 {
				break
			}
			for b[0] == 0xff {
				rn2 := f.read(mut b) or { return none }
				if rn2 == 0 {
					return none
				}
			}
			marker := b[0]
			if marker in [u8(0xd8), 0xd9, 0x01] || (marker >= 0xd0 && marker <= 0xd7) {
				continue
			}
			if (f.read(mut len_buf) or { break }) != 2 {
				break
			}
			seg_len := i64((u16(len_buf[0]) << 8) | u16(len_buf[1]))
			if marker in [u8(0xc0), 0xc1, 0xc2, 0xc3, 0xc5, 0xc6, 0xc7, 0xc9, 0xca, 0xcb, 0xcd,
				0xce, 0xcf] {
				if (f.read(mut sof) or { break }) == 5 {
					h := u32((u16(sof[1]) << 8) | u16(sof[2]))
					w := u32((u16(sof[3]) << 8) | u16(sof[4]))
					return ImageDims{w, h}
				}
				break
			}
			if seg_len < 2 {
				break
			}
			f.seek(seg_len - 2, .current) or { break }
		}
	}
	return none
}
