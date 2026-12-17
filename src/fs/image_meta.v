module fs

import encoding.binary
import os

fn read_u16_exif(buf []u8, off int, le bool) u16 {
	if off < 0 || off + 2 > buf.len {
		return 0
	}
	return if le { binary.little_endian_u16(buf[off..off + 2]) } else { binary.big_endian_u16(buf[off..off + 2]) }
}

fn read_u32_exif(buf []u8, off int, le bool) u32 {
	if off < 0 || off + 4 > buf.len {
		return 0
	}
	return if le { binary.little_endian_u32(buf[off..off + 4]) } else { binary.big_endian_u32(buf[off..off + 4]) }
}

fn read_exif_ascii(tiff []u8, count int, val_off int) string {
	if count <= 1 || count > 512 {
		return ''
	}
	if val_off < 0 || val_off + count > tiff.len {
		return ''
	}
	mut s := tiff[val_off..val_off + count].bytestr().trim_right('\x00').trim_space()
	return s
}

fn parse_exif_ifd(tiff []u8, ifd_off int, le bool, depth int, mut tags map[string]string) {
	if depth > 4 || ifd_off < 0 || ifd_off + 2 > tiff.len {
		return
	}
	n := int(read_u16_exif(tiff, ifd_off, le))
	for i := 0; i < n && i < 128; i++ {
		e := ifd_off + 2 + i * 12
		if e + 12 > tiff.len {
			break
		}
		tag := read_u16_exif(tiff, e, le)
		typ := read_u16_exif(tiff, e + 2, le)
		cnt := int(read_u32_exif(tiff, e + 4, le))
		val_off := if cnt <= 4 { e + 8 } else { int(read_u32_exif(tiff, e + 8, le)) }
		if tag == 0x8769 {
			// ExifIFD sub-pointer (depth-bounded against cyclic/malformed EXIF)
			sub_off := int(read_u32_exif(tiff, e + 8, le))
			if sub_off != ifd_off {
				parse_exif_ifd(tiff, sub_off, le, depth + 1, mut tags)
			}
			continue
		}
		if typ != 2 {
			continue
		}
		v := read_exif_ascii(tiff, cnt, val_off)
		if v.len == 0 {
			continue
		}
		match tag {
			0x010e { tags['desc'] = v }
			0x010f { tags['make'] = v }
			0x0110 { tags['model'] = v }
			0x0131 { tags['software'] = v }
			0x0132 { if 'date' !in tags { tags['date'] = v } }
			0x013b { tags['artist'] = v }
			0x9003 { tags['date'] = v }
			else {}
		}
	}
}

fn extract_xmp_fields(raw string, mut out []string) {
	for tag in ['dc:title', 'dc:description', 'dc:subject'] {
		open := '<${tag}'
		close := '</${tag}>'
		if i := raw.index(open) {
			if j := raw.index_after(close, i) {
				chunk := extract_html_text(raw[i..j].bytes()).trim_space()
				if chunk.len > 0 && chunk !in out {
					out << chunk
				}
			}
		}
	}
}

fn extract_jpeg_meta(buf []u8) string {
	mut tags := map[string]string{}
	mut xmp_parts := []string{}
	mut i := 2
	for i + 4 < buf.len {
		if buf[i] != 0xff {
			break
		}
		marker := buf[i + 1]
		if marker == 0xda || marker == 0xd9 {
			break
		}
		seg_len := int(binary.big_endian_u16(buf[i + 2..i + 4]))
		if seg_len < 2 || i + 2 + seg_len > buf.len {
			break
		}
		seg := buf[i + 4..i + 2 + seg_len]
		if marker == 0xe1 && seg.len > 14 && seg[0..6].bytestr() == 'Exif\x00\x00' {
			tiff := seg[6..]
			le := tiff[0] == `I` && tiff[1] == `I`
			be := tiff[0] == `M` && tiff[1] == `M`
			if le || be {
				ifd0 := int(read_u32_exif(tiff, 4, le))
				parse_exif_ifd(tiff, ifd0, le, 0, mut tags)
			}
		} else if marker == 0xe1 && seg.len > 29 && seg[0..28].bytestr().contains('ns.adobe.com/xap') {
			extract_xmp_fields(seg.bytestr(), mut xmp_parts)
		} else if marker == 0xfe && seg.len > 0 && seg.len <= 2048 {
			com := seg.bytestr().trim_right('\x00').trim_space()
			if com.len > 0 && com !in xmp_parts {
				xmp_parts << com
			}
		}
		i += 2 + seg_len
	}
	mut parts := []string{}
	if d := tags['date'] {
		parts << d.replace_once(':', '-').replace_once(':', '-')
	}
	if m := tags['model'] {
		mk := tags['make']
		cam := if mk.len > 0 && !m.to_lower().starts_with(mk.to_lower()) { '${mk} ${m}' } else { m }
		parts << cam
	}
	for k in ['desc', 'artist', 'software'] {
		if v := tags[k] {
			parts << v
		}
	}
	for x in xmp_parts {
		parts << x
	}
	return parts.join(' · ')
}

fn extract_png_meta(buf []u8) string {
	mut parts := []string{}
	mut i := 8
	for i + 12 <= buf.len {
		clen := int(binary.big_endian_u32(buf[i..i + 4]))
		ctype := buf[i + 4..i + 8].bytestr()
		if ctype == 'IDAT' || ctype == 'IEND' || clen < 0 || i + 12 + clen > buf.len {
			break
		}
		if ctype == 'tEXt' && clen > 0 && clen < 4096 {
			data := buf[i + 8..i + 8 + clen]
			nul := data.index(u8(0))
			if nul > 0 {
				key := data[..nul].bytestr().trim_space()
				val := data[nul + 1..].bytestr().trim_space()
				if key.to_lower() in ['title', 'description', 'comment', 'author', 'software',
					'source', 'creation time'] && val.len > 0 {
					parts << '${key}: ${val}'
				}
			}
		} else if ctype == 'iTXt' && clen > 4 && clen < 32768 {
			// PNG iTXt: keyword \0 compression_flag(1) compression_method(1) lang \0 translated_kw \0 utf8_text
			data := buf[i + 8..i + 8 + clen]
			nul1 := data.index(u8(0))
			if nul1 > 0 && nul1 + 3 < data.len && data[nul1 + 1] == 0 {
				key := data[..nul1].bytestr().trim_space()
				mut pos := nul1 + 3
				for pos < data.len && data[pos] != 0 {
					pos++
				}
				pos++ // skip lang NUL
				for pos < data.len && data[pos] != 0 {
					pos++
				}
				pos++ // skip translated keyword NUL
				if pos < data.len {
					val := data[pos..].bytestr().trim_space()
					if key == 'XML:com.adobe.xmp' && val.len > 0 {
						extract_xmp_fields(val, mut parts)
					} else if key.to_lower() in ['title', 'description', 'comment', 'author',
						'software', 'source', 'creation time'] && val.len > 0 {
						parts << '${key}: ${val}'
					}
				}
			}
		}
		i += 12 + clen
	}
	return parts.join(' · ')
}

// Fast (<0.1ms) pure-V EXIF / XMP / PNG text-chunk metadata reader.
pub fn extract_image_metadata(path string) string {
	mut f := os.open(path) or { return '' }
	defer {
		f.close()
	}
	mut buf := []u8{len: 65536}
	n := f.read(mut buf) or { return '' }
	if n < 12 {
		return ''
	}
	head := unsafe { buf[..n] }
	if head[0] == 0xff && head[1] == 0xd8 {
		return extract_jpeg_meta(head)
	}
	if head[0] == 0x89 && head[1] == `P` && head[2] == `N` && head[3] == `G` {
		return extract_png_meta(head)
	}
	return ''
}
