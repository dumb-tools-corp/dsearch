module fs

import compress.szip
import os
import strings
import domain

const max_archive_xml_bytes = u64(12 * 1024 * 1024)
const max_archive_total_bytes = u64(32 * 1024 * 1024)
const max_thumbnail_bytes = u64(8 * 1024 * 1024)

struct ZipBudget {
mut:
	bytes u64
	chars int
}

// Reusable HTML/XHTML text extractor used by standalone HTML, EPUB chapters, and ZIM articles.
pub fn extract_html_text(raw []u8) string {
	return extract_html_text_with_limit(raw, max_text_chars)
}

pub fn extract_html_text_with_limit(raw []u8, char_limit int) string {
	lim := if char_limit > 0 { char_limit } else { max_text_chars }
	mut sb := strings.new_builder(if raw.len / 2 < 4096 { 4096 } else { raw.len / 2 })
	mut b := ZipBudget{}
	append_xml_text(raw, true, lim, mut sb, mut b)
	return sb.str().trim_space()
}

fn unescape_xml(s string) string {
	if !s.contains('&') {
		return s
	}
	mut out := strings.new_builder(s.len)
	for i := 0; i < s.len; {
		if s[i] == `&` {
			semi := s.index_after(';', i + 1) or { -1 }
			if semi > i && semi - i <= 10 {
				ent := s[i + 1..semi]
				rep := match ent {
					'amp' { '&' }
					'lt' { '<' }
					'gt' { '>' }
					'quot' { '"' }
					'apos' { "'" }
					'nbsp' { ' ' }
					else { '' }
				}
				if rep.len > 0 {
					out.write_string(rep)
					i = semi + 1
					continue
				}
				if ent.starts_with('#') {
					cp := if ent.len > 2 && ent[1] in [`x`, `X`] { ent[2..].parse_uint(16, 32) or { 0 } } else { u64(ent[1..].u32()) }
					if cp > 0 {
						out.write_rune(rune(cp))
						i = semi + 1
						continue
					}
				}
			}
		}
		out.write_u8(s[i])
		i++
	}
	return out.str()
}

fn xml_local_name(raw_name string) string {
	return if idx := raw_name.last_index(':') { raw_name[idx + 1..] } else { raw_name }
}

fn xml_attr(tag_body string, key string) string {
	low_key := key.to_lower()
	for i := 0; i < tag_body.len; {
		for i < tag_body.len && tag_body[i] in [` `, `\t`, `\n`, `\r`] { i++ }
		kstart := i
		for i < tag_body.len && tag_body[i] !in [`=`, ` `, `/`] { i++ }
		kname := tag_body[kstart..i].to_lower()
		for i < tag_body.len && tag_body[i] !in [`=`, ` `] { i++ }
		if i >= tag_body.len || tag_body[i] != `=` { continue }
		i++
		for i < tag_body.len && tag_body[i] == ` ` { i++ }
		if i >= tag_body.len || tag_body[i] !in [`"`, `'`] { continue }
		q := tag_body[i]
		i++
		vstart := i
		for i < tag_body.len && tag_body[i] != q { i++ }
		val := tag_body[vstart..i]
		if i < tag_body.len { i++ }
		if kname == low_key || xml_local_name(kname) == low_key {
			return unescape_xml(val)
		}
	}
	return ''
}

fn push_break(mut sb strings.Builder, newline bool) {
	if sb.len == 0 {
		return
	}
	last := sb.byte_at(sb.len - 1)
	if newline {
		if last != `\n` {
			sb.write_u8(`\n`)
		}
	} else if last !in [` `, `\n`, `\t`] {
		sb.write_u8(` `)
	}
}

fn find_closing_raw_tag(s string, from int, tag_lower string) int {
	needle := '</${tag_lower}'
	nlen := needle.len
	mut pos := from
	for pos + nlen <= s.len {
		if s[pos] == `<` && s[pos + 1] == `/` {
			mut matched := true
			for j := 2; j < nlen; j++ {
				mut c := s[pos + j]
				if c >= `A` && c <= `Z` {
					c += 32
				}
				if c != needle[j] {
					matched = false
					break
				}
			}
			if matched {
				mut k := pos + nlen
				for k < s.len && s[k] in [` `, `\t`, `\n`, `\r`] {
					k++
				}
				if k < s.len && s[k] == `>` {
					return k + 1
				}
			}
		}
		pos++
	}
	return s.len
}

fn natural_compare(a string, b string) int {
	mut ia, mut ib := 0, 0
	for ia < a.len && ib < b.len {
		ca, cb := a[ia], b[ib]
		if ca.is_digit() && cb.is_digit() {
			sa, sb := ia, ib
			for ia < a.len && a[ia].is_digit() {
				ia++
			}
			for ib < b.len && b[ib].is_digit() {
				ib++
			}
			na := a[sa..ia].u64()
			nb := b[sb..ib].u64()
			if na != nb {
				return if na < nb { -1 } else { 1 }
			}
			if (ia - sa) != (ib - sb) {
				return if (ia - sa) < (ib - sb) { -1 } else { 1 }
			}
		} else {
			if ca != cb {
				return if ca < cb { -1 } else { 1 }
			}
			ia++
			ib++
		}
	}
	return if a.len < b.len { -1 } else if a.len > b.len { 1 } else { 0 }
}

fn append_xml_text(xml_bytes []u8, is_xhtml bool, char_limit int, mut sb strings.Builder, mut b ZipBudget) {
	s := xml_bytes.bytestr()
	mut i := 0
	mut skip_depth := 0
	for i < s.len && b.chars < char_limit {
		if s[i] == `<` {
			if s[i..].starts_with('<!--') {
				end := s.index_after('-->', i + 4) or { break }
				i = end + 3
				continue
			}
			if s[i..].starts_with('<![CDATA[') {
				end := s.index_after(']]>', i + 9) or { break }
				if skip_depth == 0 {
					txt := domain.collapse_whitespace(s[i + 9..end])
					sb.write_string(txt)
					b.chars += txt.runes().len
				}
				i = end + 3
				continue
			}
			if s[i..].starts_with('<?') || s[i..].starts_with('<!') {
				end := s.index_after('>', i + 2) or { break }
				i = end + 1
				continue
			}
			end := s.index_after('>', i + 1) or { break }
			raw_tag := s[i + 1..end].trim_space()
			i = end + 1
			if raw_tag.len == 0 {
				continue
			}
			is_end := raw_tag.starts_with('/')
			is_empty := !is_end && raw_tag.ends_with('/')
			local := xml_local_name(raw_tag.trim_left('/').trim_right('/').all_before(' ').all_before('\t').all_before('\n')).to_lower()
			if is_empty {
				if skip_depth == 0 && local in ['br', 'cr', 'line-break'] {
					push_break(mut sb, true)
				} else if skip_depth == 0 && local in ['tab', 's'] {
					push_break(mut sb, false)
				}
				continue
			}
			if is_end {
				if skip_depth > 0 {
					skip_depth--
				} else if local in ['p', 'h', 'div', 'li', 'tr', 'table-row', 'row', 'si', 'h1',
					'h2', 'h3', 'h4', 'h5', 'h6', 'page', 'title'] {
					push_break(mut sb, true)
				} else if local in ['td', 'th', 'tc', 'table-cell', 'c'] {
					push_break(mut sb, false)
				}
				continue
			}
			// Raw-text HTML blocks (<script>, <style>, <noscript>, <template>) may contain `<` operators;
			// jump directly to their closing tag so JS/CSS never swallows the rest of the document.
			if skip_depth == 0 && is_xhtml && local in ['script', 'style', 'noscript', 'template'] {
				i = find_closing_raw_tag(s, i, local)
				continue
			}
			// Keep <title> in HTML even inside <head>; skip svg and Office style/metadata noise.
			should_skip := skip_depth > 0
				|| (is_xhtml && local == 'svg')
				|| (!is_xhtml && (local in ['instrtext', 'deltext', 'fldchar', 'binary-data',
					'automatic-styles', 'font-face-decls', 'styles', 'master-styles']
				|| (local == 'c' && xml_attr(raw_tag.all_after(' '), 't') == 's')))
			if should_skip {
				skip_depth++
			} else if local in ['p', 'h', 'div', 'li', 'tr', 'table-row', 'row', 'si', 'h1', 'h2',
				'h3', 'h4', 'h5', 'h6', 'section', 'article', 'blockquote', 'page', 'title'] {
				push_break(mut sb, true)
			} else if local in ['td', 'th', 'tc', 'table-cell', 'c'] {
				push_break(mut sb, false)
			}
		} else {
			next_lt := s.index_after('<', i) or { s.len }
			if skip_depth == 0 {
				raw_chunk := unescape_xml(s[i..next_lt])
				if raw_chunk.trim_space().len > 0 {
					if raw_chunk[0] in [` `, `\t`, `\n`, `\r`] {
						push_break(mut sb, false)
					}
					clean := domain.collapse_whitespace(raw_chunk)
					sb.write_string(clean)
					b.chars += clean.runes().len
					if raw_chunk[raw_chunk.len - 1] in [` `, `\t`, `\n`, `\r`] {
						push_break(mut sb, false)
					}
				}
			}
			i = next_lt
		}
	}
}

fn zip_list_names(mut z szip.Zip) []string {
	mut names := []string{}
	for i := 0; i < (z.total() or { 0 }); i++ {
		z.open_entry_by_index(i) or { continue }
		is_dir, n := z.is_dir() or { false }, z.name()
		z.close_entry()
		if !is_dir && n.len > 0 {
			names << n
		}
	}
	return names
}

fn zip_read_member(mut z szip.Zip, target string, max_m u64, max_t u64, mut b ZipBudget) ?[]u8 {
	z.open_entry(target) or { return none }
	defer {
		z.close_entry()
	}
	sz := z.size()
	if sz > max_m || b.bytes + sz > max_t {
		return none
	}
	data := z.read_entry_bytes() or { return none }
	if u64(data.len) > max_m || b.bytes + u64(data.len) > max_t {
		return none
	}
	b.bytes += u64(data.len)
	return data
}

pub fn extract_archive_document_text(path string, ext string) string {
	return extract_archive_document_text_with_limit(path, ext, max_text_chars)
}

pub fn extract_archive_document_text_with_limit(path string, ext string, char_limit int) string {
	lim := if char_limit > 0 { char_limit } else { max_text_chars }
	mut z := szip.open_lazy(path) or { return '' }
	defer {
		z.close()
	}
	mut sb := strings.new_builder(4096)
	mut b := ZipBudget{}
	is_xhtml := ext == 'epub'
	mut members := zip_list_names(mut z).filter(fn [ext] (name string) bool {
		low := name.to_lower()
		return match ext {
			'epub' { low.ends_with('.xhtml') || low.ends_with('.html') || low.ends_with('.htm') }
			'docx' { low == 'word/document.xml' || (low.starts_with('word/header') && low.ends_with('.xml')) || (low.starts_with('word/footer') && low.ends_with('.xml')) || low in ['word/footnotes.xml', 'word/endnotes.xml'] }
			'pptx' { (low.starts_with('ppt/slides/slide') || low.starts_with('ppt/notesslides/notesslide')) && low.ends_with('.xml') }
			'xlsx' { low == 'xl/sharedstrings.xml' || (low.starts_with('xl/worksheets/sheet') && low.ends_with('.xml')) }
			'odt', 'ods', 'odp', 'odg', 'odf' { low in ['meta.xml', 'content.xml'] }
			else { low.ends_with('.xml') }
		}
	})
	members.sort_with_compare(fn (a &string, b &string) int {
		return natural_compare(*a, *b)
	})
	for name in members {
		if b.chars >= lim {
			break
		}
		if bytes := zip_read_member(mut z, name, max_archive_xml_bytes, max_archive_total_bytes, mut b) {
			push_break(mut sb, true)
			append_xml_text(bytes, is_xhtml, lim, mut sb, mut b)
		}
	}
	return sb.str().trim_space()
}

pub fn render_zip_preview(path string, preview_root string, is_epub bool) ?string {
	prefix := preview_cache_key(path)?
	dir := os.join_path(preview_root, 'doc-previews')
	os.mkdir_all(dir) or { return none }
	for ext in ['jpg', 'jpeg', 'png', 'webp'] {
		cached := os.join_path(dir, '${prefix}.${ext}')
		if os.is_file(cached) {
			return cached
		}
	}
	mut z := szip.open_lazy(path) or { return none }
	defer {
		z.close()
	}
	cands := if is_epub {
		zip_list_names(mut z).filter(it.to_lower().all_after_last('/').contains('cover')
			&& domain.is_image_extension(it))
	} else {
		['Thumbnails/thumbnail.png', 'docProps/thumbnail.png', 'docProps/thumbnail.jpeg',
			'docProps/thumbnail.jpg', 'thumbnail.png']
	}
	mut b := ZipBudget{}
	for c in cands {
		if bytes := zip_read_member(mut z, c, max_thumbnail_bytes, max_thumbnail_bytes, mut b) {
			if bytes.len > 64 {
				output := os.join_path(dir, '${prefix}.${domain.file_ext_lower(c)}')
				os.write_file_array(output, bytes) or { continue }
				return output
			}
		}
	}
	return none
}
