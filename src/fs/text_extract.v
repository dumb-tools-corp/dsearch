module fs

import compress.deflate
import compress.szip
import crypto.blake3
import encoding.binary
import encoding.hex
import os
import strings
import x.json2
import config
import domain

pub const max_extract_bytes = u64(100 * 1024 * 1024)
pub const max_text_chars = 1_000_000
const max_archive_xml_bytes = u64(12 * 1024 * 1024)
const max_archive_total_xml_bytes = u64(32 * 1024 * 1024)
const max_thumbnail_bytes = u64(8 * 1024 * 1024)

const text_exts = ['txt', 'md', 'markdown', 'rst', 'org', 'tex', 'typ', 'py', 'c', 'cpp', 'cc',
	'h', 'hpp', 'go', 'rs', 'ts', 'tsx', 'js', 'jsx', 'v', 'odin', 'java', 'kt', 'sh', 'fish',
	'zsh', 'bash', 'qml', 'json', 'toml', 'yaml', 'yml', 'csv', 'tsv', 'html', 'htm', 'xml', 'css',
	'scss', 'sql', 'ini', 'conf', 'cfg', 'log']

const office_archive_exts = ['epub', 'docx', 'pptx', 'xlsx', 'odt', 'ods', 'odp', 'odg', 'odf']
const note_exts = ['scrvn', 'xopp', 'rnote', 'svgz']

pub fn is_plain_text_path(path string) bool {
	return domain.file_ext_lower(path) in text_exts
}

pub fn is_note_document_path(path string) bool {
	return domain.file_ext_lower(path) in note_exts
}

pub fn is_office_document_path(path string) bool {
	return domain.file_ext_lower(path) in office_archive_exts
}

pub struct CompositeTextExtractor {
pub:
	images    config.ImageIndexingConfig
	notes     config.NotesIndexingConfig
	documents config.DocumentIndexingConfig
}

pub fn (e &CompositeTextExtractor) is_extractable_text(path string, size u64) bool {
	if size == 0 || size > max_extract_bytes {
		return false
	}
	low := domain.file_ext_lower(path)
	if low.len == 0 {
		return false
	}
	return low == 'pdf' || (e.notes.enabled && e.notes.matches_extension(low))
		|| e.documents.matches_extension(low) || low in text_exts
}

pub fn (e &CompositeTextExtractor) is_indexable_image(path string, size u64) bool {
	if !e.images.enabled || !domain.is_image_extension(path) {
		return false
	}
	if size < e.images.min_file_bytes || size > e.images.max_file_bytes {
		return false
	}
	parent := os.dir(path)
	for comp in parent.split(os.path_separator) {
		low := comp.to_lower()
		for ex in e.images.excluded_directories {
			if low == ex.to_lower() {
				return false
			}
		}
	}
	if dims := get_image_dimensions(path) {
		if dims.width < e.images.min_dimension || dims.height < e.images.min_dimension {
			return false
		}
	}
	return true
}

pub fn (e &CompositeTextExtractor) extract_text(path string, size u64) string {
	if size == 0 || size > max_extract_bytes {
		return ''
	}
	low := domain.file_ext_lower(path)
	if low == 'pdf' {
		return extract_pdf_text(path)
	}
	if e.notes.enabled && e.notes.matches_extension(low) {
		return extract_note_text_with_bin(path, e.notes.binary)
	}
	if e.documents.matches_extension(low) {
		return extract_archive_document_text(path, low)
	}
	if low in text_exts {
		raw := os.read_file(path) or { return '' }
		return domain.take_runes(raw, max_text_chars)
	}
	return ''
}

pub fn hash_file_blake3(path string) !string {
	mut f := os.open(path)!
	defer {
		f.close()
	}
	mut hasher := blake3.Digest.new_hash()!
	mut buf := []u8{len: 64 * 1024}
	for {
		n := f.read(mut buf) or { break }
		if n == 0 {
			break
		}
		hasher.write(buf[..n])!
	}
	return hex.encode(hasher.checksum(32))
}

pub fn hash_bytes_blake3(data []u8) string {
	return hex.encode(blake3.sum256(data))
}

fn run_cmd_stdout(bin string, args []string) ?string {
	mut p := os.new_process(os.find_abs_path_of_executable(bin) or { bin })
	p.set_args(args)
	p.set_redirect_stdio()
	p.run()
	out := p.stdout_slurp()
	p.wait()
	code := p.code
	p.close()
	if code == 0 {
		return out
	}
	return none
}

fn run_cmd_status(bin string, args []string) bool {
	mut p := os.new_process(os.find_abs_path_of_executable(bin) or { bin })
	p.set_args(args)
	p.set_redirect_stdio()
	p.run()
	_ := p.stdout_slurp()
	p.wait()
	code := p.code
	p.close()
	return code == 0
}

fn resolve_note_bin(note_bin_name string) string {
	if resolved := config.resolve_executable(note_bin_name) {
		return resolved
	}
	return note_bin_name
}

pub fn extract_pdf_text(path string) string {
	out := run_cmd_stdout('pdftotext', ['-q', '-enc', 'UTF-8', path, '-']) or { return '' }
	return domain.take_runes(out, max_text_chars)
}

pub fn extract_note_text_with_bin(path string, note_bin_name string) string {
	out := run_cmd_stdout(resolve_note_bin(note_bin_name), ['text', path]) or { return '' }
	return domain.take_runes(out.replace('\x0c', '\n\n'), max_text_chars)
}

pub struct ExtractedPage {
pub mut:
	page_no int
	body    string
	preview string
}

pub fn extract_pdf_pages(path string, max_pages int) []ExtractedPage {
	info_text := run_cmd_stdout('pdfinfo', [path]) or { return [] }
	mut page_count := 0
	for line in info_text.split_into_lines() {
		if line.starts_with('Pages:') {
			page_count = line.all_after('Pages:').trim_space().int()
			break
		}
	}
	if page_count <= 0 {
		return []
	}
	limit := if max_pages < 1 {
		1
	} else if max_pages > 5_000 {
		5_000
	} else {
		max_pages
	}
	pages_to_index := if page_count < limit { page_count } else { limit }
	extracted := run_cmd_stdout('pdftotext', [
		'-q',
		'-enc',
		'UTF-8',
		'-layout',
		'-f',
		'1',
		'-l',
		'${pages_to_index}',
		path,
		'-',
	]) or { return [] }
	parts := extracted.split('\x0c')
	mut pages := []ExtractedPage{cap: pages_to_index}
	for page := 1; page <= pages_to_index; page++ {
		raw := if page - 1 < parts.len { parts[page - 1] } else { '' }
		pages << ExtractedPage{
			page_no: page
			body: domain.take_runes(raw, 40_000)
			preview: ''
		}
	}
	return pages
}

pub fn extract_note_pages_with_bin(path string, note_bin_name string, max_pages int) []ExtractedPage {
	note_bin := resolve_note_bin(note_bin_name)
	info_raw := run_cmd_stdout(note_bin, ['info', path]) or { return [] }
	meta := json2.decode[json2.Any](info_raw) or { return [] }
	mp := meta.as_map()
	page_count := mp['pages'] or { json2.Any(0) }.int()
	if page_count <= 0 {
		return []
	}
	limit := if max_pages < 1 {
		1
	} else if max_pages > 2_000 {
		2_000
	} else {
		max_pages
	}
	pages_to_index := if page_count < limit { page_count } else { limit }
	extracted := run_cmd_stdout(note_bin, ['text', path]) or { '' }
	parts := extracted.split('\x0c')
	mut pages := []ExtractedPage{cap: pages_to_index}
	for page := 1; page <= pages_to_index; page++ {
		raw := if page - 1 < parts.len { parts[page - 1].trim_space() } else { '' }
		pages << ExtractedPage{
			page_no: page
			body: domain.take_runes(raw, 40_000)
			preview: ''
		}
	}
	return pages
}

pub fn render_pdf_page(path string, page_no int, preview_root string) ?string {
	if page_no < 1 || !os.is_file(path) {
		return none
	}
	digest := hash_file_blake3(path) or { return none }
	key := hash_bytes_blake3(path.bytes())
	dir := os.join_path(preview_root, 'pdf-pages', '${key}-${digest[..12]}')
	os.mkdir_all(dir) or { return none }
	output := os.join_path(dir, 'page-${page_no}.png')
	if os.is_file(output) {
		return output
	}
	prefix := os.join_path(dir, 'page-${page_no}')
	ok := run_cmd_status('pdftoppm', [
		'-f',
		'${page_no}',
		'-l',
		'${page_no}',
		'-singlefile',
		'-scale-to',
		'900',
		'-png',
		path,
		prefix,
	])
	if ok && os.is_file(output) {
		return output
	}
	return none
}

pub fn render_note_page_for_ocr_temp(path string, page_no int, note_bin_name string, seq u64) ?string {
	if page_no < 1 || !os.is_file(path) {
		return none
	}
	tmp := os.join_path(os.temp_dir(), 'dsearch-note-ocr-${os.getpid()}-${seq}-p${page_no}.png')
	ok := run_cmd_status(resolve_note_bin(note_bin_name), [
		'render',
		path,
		'-p',
		'${page_no}',
		'-o',
		tmp,
		'--scale-to',
		'1600',
		'--ocr',
	])
	if ok && os.is_file(tmp) {
		return tmp
	}
	os.rm(tmp) or {}
	return none
}

// ---------------------------------------------------------------------------
// Pure-V Resilient ZIP Reader (central directory via szip + streaming LFH fallback)
// ---------------------------------------------------------------------------

struct ResilientZip {
mut:
	use_szip bool
	archive  &szip.Zip = unsafe { nil }
	streamed map[string][]u8
	order    []string
}

fn (mut rz ResilientZip) close() {
	if rz.use_szip && rz.archive != unsafe { nil } {
		rz.archive.close()
	}
}

fn open_resilient_zip(path string, max_total_bytes u64, filter fn (string) bool) ?ResilientZip {
	if mut z := szip.open_lazy(path) {
		return ResilientZip{
			use_szip: true
			archive: z
		}
	}
	// Streaming Local File Header fallback for truncated ZIPs (missing EOCD).
	raw := os.read_bytes(path) or { return none }
	mut streamed := map[string][]u8{}
	mut order := []string{}
	mut total := u64(0)
	mut pos := 0
	for pos + 30 <= raw.len {
		if !(raw[pos] == 0x50 && raw[pos + 1] == 0x4b && raw[pos + 2] == 0x03
			&& raw[pos + 3] == 0x04) {
			break
		}
		flags := binary.little_endian_u16(raw[pos + 6..pos + 8])
		method := binary.little_endian_u16(raw[pos + 8..pos + 10])
		csize := int(binary.little_endian_u32(raw[pos + 18..pos + 22]))
		name_len := int(binary.little_endian_u16(raw[pos + 26..pos + 28]))
		extra_len := int(binary.little_endian_u16(raw[pos + 28..pos + 30]))
		name_start := pos + 30
		data_start := name_start + name_len + extra_len
		if data_start > raw.len {
			break
		}
		name := raw[name_start..name_start + name_len].bytestr()
		has_dd := (flags & 0x08) != 0
		mut consumed := 0
		mut decoded := []u8{}
		if method == 0 {
			if csize < 0 || data_start + csize > raw.len {
				break
			}
			consumed = csize
			if !name.ends_with('/') && filter(name) {
				decoded = raw[data_start..data_start + csize].clone()
			}
		} else if method == 8 {
			cap := int(if max_archive_xml_bytes < max_total_bytes {
				max_archive_xml_bytes
			} else {
				max_total_bytes
			})
			res := deflate.decompress_raw_bounded(raw[data_start..], cap) or { break }
			consumed = if csize > 0 && !has_dd { csize } else { res.consumed }
			if !name.ends_with('/') && filter(name) {
				decoded = res.decoded
			}
		} else {
			if csize <= 0 || data_start + csize > raw.len {
				break
			}
			consumed = csize
		}
		pos = data_start + consumed
		if has_dd && pos + 12 <= raw.len {
			if pos + 16 <= raw.len && raw[pos] == 0x50 && raw[pos + 1] == 0x4b
				&& raw[pos + 2] == 0x07 && raw[pos + 3] == 0x08 {
				pos += 16
			} else {
				pos += 12
			}
		}
		if decoded.len > 0 && total + u64(decoded.len) <= max_total_bytes {
			total += u64(decoded.len)
			streamed[name] = decoded
			order << name
		}
	}
	if order.len == 0 {
		return none
	}
	return ResilientZip{
		use_szip: false
		streamed: streamed
		order: order
	}
}

fn (mut rz ResilientZip) list_names() []string {
	if !rz.use_szip {
		return rz.order.clone()
	}
	mut names := []string{}
	tot := rz.archive.total() or { return names }
	for i := 0; i < tot; i++ {
		rz.archive.open_entry_by_index(i) or { continue }
		is_dir := rz.archive.is_dir() or { false }
		n := rz.archive.name()
		rz.archive.close_entry()
		if !is_dir && n.len > 0 {
			names << n
		}
	}
	return names
}

struct ByteBudget {
mut:
	total u64
}

struct CharBudget {
mut:
	count int
}

fn (mut rz ResilientZip) read_member(target string, max_member u64, max_total u64, mut budget ByteBudget) ?[]u8 {
	norm_target := normalize_zip_path(target)
	if !rz.use_szip {
		if target in rz.streamed {
			b := rz.streamed[target]
			if u64(b.len) <= max_member && budget.total + u64(b.len) <= max_total {
				budget.total += u64(b.len)
				return b
			}
			return none
		}
		low_t := norm_target.to_lower()
		for k, b in rz.streamed {
			if normalize_zip_path(k).to_lower() == low_t {
				if u64(b.len) <= max_member && budget.total + u64(b.len) <= max_total {
					budget.total += u64(b.len)
					return b
				}
				return none
			}
		}
		return none
	}

	mut opened := false
	if _ := rz.archive.open_entry(target) {
		opened = true
	} else if _ := rz.archive.open_entry(norm_target) {
		opened = true
	} else {
		low_t := norm_target.to_lower()
		tot := rz.archive.total() or { 0 }
		for i := 0; i < tot; i++ {
			rz.archive.open_entry_by_index(i) or { continue }
			if normalize_zip_path(rz.archive.name()).to_lower() == low_t {
				opened = true
				break
			}
			rz.archive.close_entry()
		}
	}
	if !opened {
		return none
	}
	defer {
		rz.archive.close_entry()
	}
	sz := rz.archive.size()
	if sz > max_member || budget.total + sz > max_total {
		return none
	}
	data := rz.archive.read_entry_bytes() or { return none }
	if u64(data.len) > max_member || budget.total + u64(data.len) > max_total {
		return none
	}
	budget.total += u64(data.len)
	return data
}

fn hex_nibble(b u8) int {
	if b >= `0` && b <= `9` {
		return int(b - `0`)
	}
	if b >= `a` && b <= `f` {
		return int(b - `a` + 10)
	}
	if b >= `A` && b <= `F` {
		return int(b - `A` + 10)
	}
	return -1
}

fn percent_decode(input string) string {
	mut out := []u8{cap: input.len}
	mut i := 0
	for i < input.len {
		if input[i] == `%` && i + 2 < input.len {
			hi := hex_nibble(input[i + 1])
			lo := hex_nibble(input[i + 2])
			if hi >= 0 && lo >= 0 {
				out << u8((hi << 4) | lo)
				i += 3
				continue
			}
		}
		out << input[i]
		i++
	}
	return out.bytestr()
}

fn normalize_zip_path(raw string) string {
	replaced := raw.replace('\\', '/')
	mut parts := []string{}
	for seg in replaced.split('/') {
		if seg == '' || seg == '.' {
			continue
		}
		if seg == '..' {
			if parts.len > 0 {
				parts.pop()
			}
		} else {
			parts << seg
		}
	}
	return parts.join('/')
}

fn resolve_zip_rel_path(base_dir string, href string) string {
	clean := percent_decode(href.all_before('#').trim_space())
	if base_dir.len == 0 || clean.starts_with('/') {
		return normalize_zip_path(clean)
	}
	return normalize_zip_path('${base_dir}/${clean}')
}

fn extract_numeric_suffix(name string) u32 {
	base := name.all_after_last('/').all_before('.')
	mut digits := strings.new_builder(8)
	for i := 0; i < base.len; i++ {
		if base[i] >= `0` && base[i] <= `9` {
			digits.write_u8(base[i])
		}
	}
	s := digits.str()
	if s.len == 0 {
		return max_u32
	}
	return u32(s.u64())
}

// ---------------------------------------------------------------------------
// Pure-V Structured XML/XHTML Text Extractor (EPUB / DOCX / PPTX / XLSX / ODF)
// ---------------------------------------------------------------------------

fn unescape_xml(s string) string {
	if !s.contains('&') {
		return s
	}
	mut out := strings.new_builder(s.len)
	mut i := 0
	for i < s.len {
		if s[i] == `&` {
			semi := s.index_after(';', i + 1) or { -1 }
			if semi > i && semi - i <= 10 {
				ent := s[i + 1..semi]
				if ent == 'amp' {
					out.write_u8(`&`)
					i = semi + 1
					continue
				} else if ent == 'lt' {
					out.write_u8(`<`)
					i = semi + 1
					continue
				} else if ent == 'gt' {
					out.write_u8(`>`)
					i = semi + 1
					continue
				} else if ent == 'quot' {
					out.write_u8(`"`)
					i = semi + 1
					continue
				} else if ent == 'apos' {
					out.write_u8(`'`)
					i = semi + 1
					continue
				} else if ent == 'nbsp' {
					out.write_u8(` `)
					i = semi + 1
					continue
				} else if ent.starts_with('#x') || ent.starts_with('#X') {
					cp := ent[2..].parse_uint(16, 32) or { 0 }
					if cp > 0 {
						out.write_rune(rune(cp))
						i = semi + 1
						continue
					}
				} else if ent.starts_with('#') {
					cp := ent[1..].u32()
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

fn strip_inline_html(raw string) string {
	if !raw.contains('<') {
		return raw.trim_space()
	}
	mut out := strings.new_builder(raw.len)
	mut in_tag := false
	for i := 0; i < raw.len; i++ {
		ch := raw[i]
		if ch == `<` {
			in_tag = true
			out.write_u8(` `)
		} else if ch == `>` {
			in_tag = false
		} else if !in_tag {
			out.write_u8(ch)
		}
	}
	return domain.collapse_whitespace(out.str())
}

fn xml_local_name(raw_name string) string {
	if idx := raw_name.last_index(':') {
		return raw_name[idx + 1..]
	}
	return raw_name
}

fn xml_attr(tag_body string, key string) string {
	// Parse key="val" or key='val' inside a tag header.
	low_key := key.to_lower()
	mut i := 0
	for i < tag_body.len {
		for i < tag_body.len && (tag_body[i] == ` ` || tag_body[i] == `\t`
			|| tag_body[i] == `\n` || tag_body[i] == `\r`) {
			i++
		}
		kstart := i
		for i < tag_body.len && tag_body[i] != `=` && tag_body[i] != ` ` && tag_body[i] != `/` {
			i++
		}
		kname := tag_body[kstart..i].to_lower()
		for i < tag_body.len && tag_body[i] != `=` && tag_body[i] != ` ` {
			i++
		}
		if i >= tag_body.len || tag_body[i] != `=` {
			continue
		}
		i++ // skip '='
		for i < tag_body.len && tag_body[i] == ` ` {
			i++
		}
		if i >= tag_body.len {
			break
		}
		q := tag_body[i]
		if q != `"` && q != `'` {
			continue
		}
		i++
		vstart := i
		for i < tag_body.len && tag_body[i] != q {
			i++
		}
		val := tag_body[vstart..i]
		if i < tag_body.len {
			i++
		}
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
	} else if last != ` ` && last != `\n` && last != `\t` {
		sb.write_u8(` `)
	}
}

fn append_collapsed_text(src string, mut sb strings.Builder, mut chars CharBudget) {
	mut pending_space := false
	for r in src.runes() {
		if chars.count >= max_text_chars {
			break
		}
		if r in [` `, `\t`, `\n`, `\r`] {
			if sb.len > 0 {
				last := sb.byte_at(sb.len - 1)
				if last != ` ` && last != `\n` && last != `\t` {
					pending_space = true
				}
			}
			continue
		}
		if pending_space {
			sb.write_u8(` `)
			chars.count++
			if chars.count >= max_text_chars {
				break
			}
			pending_space = false
		}
		sb.write_rune(r)
		chars.count++
	}
	if pending_space && chars.count < max_text_chars && sb.len > 0 {
		last := sb.byte_at(sb.len - 1)
		if last != ` ` && last != `\n` && last != `\t` {
			sb.write_u8(` `)
			chars.count++
		}
	}
}

fn append_structured_xml_text(xml_bytes []u8, is_xhtml bool, mut sb strings.Builder, mut chars CharBudget) {
	s := xml_bytes.bytestr()
	mut i := 0
	mut skip_depth := 0
	for i < s.len && chars.count < max_text_chars {
		if s[i] == `<` {
			if s[i..].starts_with('<!--') {
				end := s.index_after('-->', i + 4) or { break }
				i = end + 3
				continue
			}
			if s[i..].starts_with('<![CDATA[') {
				end := s.index_after(']]>', i + 9) or { break }
				if skip_depth == 0 {
					append_collapsed_text(s[i + 9..end], mut sb, mut chars)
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
			mut name_src := if is_end { raw_tag[1..] } else { raw_tag }
			if is_empty {
				name_src = name_src[..name_src.len - 1]
			}
			mut sp := 0
			for sp < name_src.len && name_src[sp] != ` ` && name_src[sp] != `\t`
				&& name_src[sp] != `\n` && name_src[sp] != `\r` {
				sp++
			}
			local := xml_local_name(name_src[..sp]).to_lower()

			if is_empty {
				if skip_depth == 0 {
					if local in ['br', 'cr', 'line-break'] {
						push_break(mut sb, true)
					} else if local in ['tab', 's'] {
						push_break(mut sb, false)
					}
				}
				continue
			}
			if is_end {
				if skip_depth > 0 {
					skip_depth--
				} else if local in ['p', 'h', 'div', 'li', 'tr', 'table-row', 'si', 'h1', 'h2',
					'h3', 'h4', 'h5', 'h6', 'page'] {
					push_break(mut sb, true)
				} else if local in ['td', 'th', 'tc', 'table-cell'] {
					push_break(mut sb, false)
				}
				continue
			}
			should_skip := skip_depth > 0 || (is_xhtml && local in ['script', 'style', 'head'])
				|| (!is_xhtml && local in ['instrtext', 'deltext', 'fldchar', 'binary-data',
					'automatic-styles', 'font-face-decls', 'styles', 'master-styles'])
			if should_skip {
				skip_depth++
			} else if local in ['p', 'h', 'div', 'li', 'tr', 'table-row', 'si', 'h1', 'h2', 'h3',
				'h4', 'h5', 'h6', 'section', 'article', 'blockquote', 'page'] {
				push_break(mut sb, true)
			} else if local in ['td', 'th', 'tc', 'table-cell'] {
				push_break(mut sb, false)
			}
		} else {
			next_lt := s.index_after('<', i) or { s.len }
			if skip_depth == 0 {
				txt := unescape_xml(s[i..next_lt])
				if txt.trim_space().len > 0 || (txt.contains(' ') && sb.len > 0) {
					append_collapsed_text(txt, mut sb, mut chars)
				}
			}
			i = next_lt
		}
	}
}

fn append_odf_meta_text(xml_bytes []u8, mut sb strings.Builder, mut chars CharBudget) {
	s := xml_bytes.bytestr()
	mut i := 0
	mut in_meta := false
	for i < s.len && chars.count < max_text_chars {
		if s[i] == `<` {
			end := s.index_after('>', i + 1) or { break }
			raw := s[i + 1..end].trim_space()
			i = end + 1
			if raw.starts_with('/') {
				in_meta = false
			} else if !raw.ends_with('/') {
				name := xml_local_name(raw.all_before(' ')).to_lower()
				if name in ['title', 'subject', 'description', 'keyword', 'creator',
					'initial-creator'] {
					in_meta = true
				}
			}
		} else {
			next_lt := s.index_after('<', i) or { s.len }
			if in_meta {
				t := unescape_xml(s[i..next_lt]).trim_space()
				if t.len > 0 {
					push_break(mut sb, true)
					append_collapsed_text(t, mut sb, mut chars)
				}
			}
			i = next_lt
		}
	}
}

fn append_xlsx_sheet_text(xml_bytes []u8, mut sb strings.Builder, mut chars CharBudget) {
	s := xml_bytes.bytestr()
	mut i := 0
	mut cell_is_shared := false
	mut cell_is_text := false
	mut in_inline_t := false
	mut in_v := false
	for i < s.len && chars.count < max_text_chars {
		if s[i] == `<` {
			end := s.index_after('>', i + 1) or { break }
			raw := s[i + 1..end].trim_space()
			i = end + 1
			if raw.len == 0 || raw.starts_with('?') || raw.starts_with('!') {
				continue
			}
			is_end := raw.starts_with('/')
			if raw.ends_with('/') && !is_end {
				continue
			}
			clean := if is_end { raw[1..] } else { raw }
			local := xml_local_name(clean.all_before(' ')).to_lower()
			if is_end {
				match local {
					'row' { push_break(mut sb, true) }
					'c' {
						cell_is_shared = false
						cell_is_text = false
					}
					't' { in_inline_t = false }
					'v' { in_v = false }
					else {}
				}
			} else {
				match local {
					'row' { push_break(mut sb, true) }
					'c' {
						cell_is_shared = false
						cell_is_text = false
						tv := xml_attr(clean.all_after(' '), 't')
						if tv == 's' {
							cell_is_shared = true
						} else if tv in ['inlineStr', 'str'] {
							cell_is_text = true
						}
					}
					't' {
						if !cell_is_shared {
							in_inline_t = true
						}
					}
					'v' {
						if !cell_is_shared && cell_is_text {
							in_v = true
						}
					}
					else {}
				}
			}
		} else {
			next_lt := s.index_after('<', i) or { s.len }
			if in_inline_t || in_v {
				t := unescape_xml(s[i..next_lt]).trim_space()
				if t.len > 0 {
					push_break(mut sb, false)
					append_collapsed_text(t, mut sb, mut chars)
				}
			}
			i = next_lt
		}
	}
}

struct EpubManifestItem {
	href       string
	media_type string
}

struct EpubPackageInfo {
mut:
	metadata_lines []string
	spine_files    []string
	cover_path     string
}

fn parse_epub_package(mut zip ResilientZip, mut total ByteBudget) EpubPackageInfo {
	mut info := EpubPackageInfo{}
	mut opf_path := ''
	if container := zip.read_member('META-INF/container.xml', max_archive_xml_bytes, max_archive_total_xml_bytes,
		mut total) {
		s := container.bytestr()
		mut i := 0
		for i < s.len {
			lt := s.index_after('<', i) or { break }
			gt := s.index_after('>', lt + 1) or { break }
			tag := s[lt + 1..gt].trim_space()
			i = gt + 1
			if xml_local_name(tag.all_before(' ')).to_lower() == 'rootfile' {
				fp := xml_attr(tag.all_after(' '), 'full-path')
				if fp.len > 0 {
					opf_path = percent_decode(fp.trim_space())
					break
				}
			}
		}
	}
	if opf_path.len == 0 {
		for name in zip.list_names() {
			if name.to_lower().ends_with('.opf') {
				opf_path = name
				break
			}
		}
	}
	if opf_path.len > 0 {
		base_dir := if opf_path.contains('/') { opf_path.all_before_last('/') } else { '' }
		if opf_bytes := zip.read_member(opf_path, max_archive_xml_bytes, max_archive_total_xml_bytes,
			mut total) {
			s := opf_bytes.bytestr()
			mut manifest := map[string]EpubManifestItem{}
			mut spine_ids := []string{}
			mut cover_id := ''
			mut cover_direct := ''
			mut in_meta := false
			mut is_desc := false
			mut i := 0
			for i < s.len {
				if s[i] == `<` {
					end := s.index_after('>', i + 1) or { break }
					raw := s[i + 1..end].trim_space()
					i = end + 1
					if raw.starts_with('/') {
						in_meta = false
						is_desc = false
						continue
					}
					clean := raw.trim_right('/')
					local := xml_local_name(clean.all_before(' ')).to_lower()
					attrs := clean.all_after(' ')
					if local in ['title', 'creator', 'subject', 'description']
						&& !raw.ends_with('/') {
						in_meta = true
						is_desc = local == 'description'
					} else if local == 'item' {
						id := xml_attr(attrs, 'id')
						href := xml_attr(attrs, 'href')
						mt := xml_attr(attrs, 'media-type')
						props := xml_attr(attrs, 'properties')
						if 'cover-image' in props.fields() && href.len > 0 {
							cover_direct = href
						}
						if id.len > 0 && href.len > 0 {
							manifest[id] = EpubManifestItem{href, mt}
						}
					} else if local == 'itemref' {
						idref := xml_attr(attrs, 'idref')
						if idref.len > 0 {
							spine_ids << idref
						}
					} else if local == 'meta' {
						mname := xml_attr(attrs, 'name')
						mcontent := xml_attr(attrs, 'content')
						if mname.to_lower() == 'cover' && mcontent.len > 0 {
							cover_id = mcontent
						}
					}
				} else {
					next_lt := s.index_after('<', i) or { s.len }
					if in_meta {
						raw_txt := unescape_xml(s[i..next_lt])
						cleaned := if is_desc { strip_inline_html(raw_txt) } else { raw_txt.trim_space() }
						if cleaned.len > 0 {
							info.metadata_lines << cleaned
						}
					}
					i = next_lt
				}
			}
			if cover_direct.len > 0 {
				info.cover_path = resolve_zip_rel_path(base_dir, cover_direct)
			} else if cover_id.len > 0 && cover_id in manifest {
				item := manifest[cover_id]
				if item.media_type.starts_with('image/')
					|| domain.file_ext_lower(item.href) in ['jpg', 'jpeg', 'png', 'webp', 'gif'] {
					info.cover_path = resolve_zip_rel_path(base_dir, item.href)
				}
			}
			for idref in spine_ids {
				if idref in manifest {
					item := manifest[idref]
					low_h := item.href.to_lower()
					if item.media_type.contains('html') || low_h.ends_with('.xhtml')
						|| low_h.ends_with('.html') || low_h.ends_with('.htm')
						|| low_h.ends_with('.xml') {
						info.spine_files << resolve_zip_rel_path(base_dir, item.href)
					}
				}
			}
		}
	}
	if info.spine_files.len == 0 {
		mut fb := []string{}
		for name in zip.list_names() {
			low := name.to_lower()
			if low.ends_with('.xhtml') || low.ends_with('.html') || low.ends_with('.htm') {
				fb << name
			}
		}
		fb.sort()
		info.spine_files = fb
	}
	if info.cover_path.len == 0 {
		for name in zip.list_names() {
			low := name.to_lower()
			fname := low.all_after_last('/')
			if fname.contains('cover') && domain.file_ext_lower(low) in ['jpg', 'jpeg', 'png',
				'webp'] {
				info.cover_path = name
				break
			}
		}
	}
	return info
}

fn epub_member_filter(name string) bool {
	low := name.to_lower()
	return low == 'meta-inf/container.xml' || low.ends_with('.opf') || low.ends_with('.xhtml')
		|| low.ends_with('.html') || low.ends_with('.htm') || low.ends_with('.xml')
}

fn is_office_member(ext string, low string) bool {
	return match ext {
		'docx' {
			low == 'word/document.xml'
				|| (low.starts_with('word/header') && low.ends_with('.xml'))
				|| (low.starts_with('word/footer') && low.ends_with('.xml'))
				|| low == 'word/footnotes.xml' || low == 'word/endnotes.xml'
		}
		'pptx' {
			(low.starts_with('ppt/slides/slide') && low.ends_with('.xml'))
				|| (low.starts_with('ppt/notesslides/notesslide') && low.ends_with('.xml'))
		}
		'odt', 'ods', 'odp', 'odg', 'odf' {
			low == 'meta.xml' || low == 'content.xml'
		}
		'xlsx' {
			low == 'xl/sharedstrings.xml'
				|| (low.starts_with('xl/worksheets/sheet') && low.ends_with('.xml'))
		}
		else {
			low.ends_with('.xml')
		}
	}
}

pub fn extract_archive_document_text(path string, ext string) string {
	if ext == 'epub' {
		mut zip := open_resilient_zip(path, max_archive_total_xml_bytes, epub_member_filter) or {
			return ''
		}
		defer {
			zip.close()
		}
		mut sb := strings.new_builder(4096)
		mut chars := CharBudget{}
		mut total := ByteBudget{}
		pkg := parse_epub_package(mut zip, mut total)
		for meta in pkg.metadata_lines {
			if chars.count >= max_text_chars {
				break
			}
			push_break(mut sb, true)
			append_collapsed_text(meta, mut sb, mut chars)
		}
		mut any_chap := false
		for chap in pkg.spine_files {
			if chars.count >= max_text_chars {
				break
			}
			if bytes := zip.read_member(chap, max_archive_xml_bytes, max_archive_total_xml_bytes,
				mut total) {
				any_chap = true
				push_break(mut sb, true)
				append_structured_xml_text(bytes, true, mut sb, mut chars)
			}
		}
		if !any_chap && chars.count < max_text_chars {
			mut htmls := []string{}
			for n in zip.list_names() {
				low := n.to_lower()
				if low.ends_with('.xhtml') || low.ends_with('.html') || low.ends_with('.htm') {
					htmls << n
				}
			}
			htmls.sort()
			for chap in htmls {
				if chars.count >= max_text_chars {
					break
				}
				if bytes := zip.read_member(chap, max_archive_xml_bytes, max_archive_total_xml_bytes,
					mut total) {
					push_break(mut sb, true)
					append_structured_xml_text(bytes, true, mut sb, mut chars)
				}
			}
		}
		return sb.str().trim_space()
	}

	mut zip := open_resilient_zip(path, max_archive_total_xml_bytes, fn [ext] (name string) bool {
		return is_office_member(ext, name.to_lower())
	}) or { return '' }
	defer {
		zip.close()
	}
	mut members := []string{}
	for name in zip.list_names() {
		if is_office_member(ext, name.to_lower()) {
			members << name
		}
	}
	members.sort_with_compare(fn (a &string, b &string) int {
		a_low := a.to_lower()
		b_low := b.to_lower()
		a_p := if a_low in ['word/document.xml', 'meta.xml', 'xl/sharedstrings.xml'] {
			0
		} else if a_low.starts_with('ppt/slides/') {
			1
		} else {
			2
		}
		b_p := if b_low in ['word/document.xml', 'meta.xml', 'xl/sharedstrings.xml'] {
			0
		} else if b_low.starts_with('ppt/slides/') {
			1
		} else {
			2
		}
		if a_p != b_p {
			return if a_p < b_p { -1 } else { 1 }
		}
		an := extract_numeric_suffix(*a)
		bn := extract_numeric_suffix(*b)
		if an != bn {
			return if an < bn { -1 } else { 1 }
		}
		return if *a < *b { -1 } else if *a > *b { 1 } else { 0 }
	})

	mut sb := strings.new_builder(4096)
	mut chars := CharBudget{}
	mut total := ByteBudget{}
	for name in members {
		if chars.count >= max_text_chars {
			break
		}
		if bytes := zip.read_member(name, max_archive_xml_bytes, max_archive_total_xml_bytes,
			mut total) {
			low := name.to_lower()
			push_break(mut sb, true)
			if ext in ['odt', 'ods', 'odp', 'odg', 'odf'] && low == 'meta.xml' {
				append_odf_meta_text(bytes, mut sb, mut chars)
			} else if ext == 'xlsx' && low.starts_with('xl/worksheets/sheet') {
				append_xlsx_sheet_text(bytes, mut sb, mut chars)
			} else {
				append_structured_xml_text(bytes, false, mut sb, mut chars)
			}
		}
	}
	return sb.str().trim_space()
}

pub fn render_epub_cover(path string, preview_root string) ?string {
	if !os.is_file(path) {
		return none
	}
	digest := hash_file_blake3(path) or { return none }
	key := hash_bytes_blake3(path.bytes())
	dir := os.join_path(preview_root, 'doc-previews')
	os.mkdir_all(dir) or { return none }
	prefix := '${key}-${digest[..12]}'
	for ext in ['jpg', 'jpeg', 'png', 'webp', 'gif'] {
		cached := os.join_path(dir, '${prefix}.${ext}')
		if os.is_file(cached) {
			return cached
		}
	}
	mut zip := open_resilient_zip(path, max_archive_total_xml_bytes, fn (name string) bool {
		low := name.to_lower()
		return low == 'meta-inf/container.xml' || low.ends_with('.opf')
			|| domain.file_ext_lower(low) in ['jpg', 'jpeg', 'png', 'webp', 'gif']
	}) or { return none }
	defer {
		zip.close()
	}
	mut total := ByteBudget{}
	pkg := parse_epub_package(mut zip, mut total)
	if pkg.cover_path.len == 0 {
		return none
	}
	mut img_total := ByteBudget{}
	bytes := zip.read_member(pkg.cover_path, max_thumbnail_bytes, max_thumbnail_bytes, mut img_total) or {
		return none
	}
	if bytes.len < 64 {
		return none
	}
	mut ext := domain.file_ext_lower(pkg.cover_path)
	if ext !in ['jpg', 'jpeg', 'png', 'webp', 'gif'] {
		ext = 'jpg'
	}
	output := os.join_path(dir, '${prefix}.${ext}')
	os.write_file_array(output, bytes) or { return none }
	return output
}

pub fn render_office_thumbnail(path string, preview_root string) ?string {
	if !os.is_file(path) {
		return none
	}
	digest := hash_file_blake3(path) or { return none }
	key := hash_bytes_blake3(path.bytes())
	dir := os.join_path(preview_root, 'doc-previews')
	os.mkdir_all(dir) or { return none }
	prefix := '${key}-${digest[..12]}'
	for ext in ['png', 'jpeg', 'jpg'] {
		cached := os.join_path(dir, '${prefix}.${ext}')
		if os.is_file(cached) {
			return cached
		}
	}
	cands := ['Thumbnails/thumbnail.png', 'docProps/thumbnail.png', 'docProps/thumbnail.jpeg',
		'docProps/thumbnail.jpg', 'thumbnail.png']
	mut zip := open_resilient_zip(path, max_thumbnail_bytes, fn [cands] (name string) bool {
		low := name.to_lower()
		for c in cands {
			if c.to_lower() == low {
				return true
			}
		}
		return false
	}) or { return none }
	defer {
		zip.close()
	}
	mut total := ByteBudget{}
	for cand in cands {
		if bytes := zip.read_member(cand, max_thumbnail_bytes, max_thumbnail_bytes, mut total) {
			if bytes.len > 64 {
				ext := domain.file_ext_lower(cand)
				output := os.join_path(dir, '${prefix}.${ext}')
				os.write_file_array(output, bytes) or { continue }
				return output
			}
		}
	}
	return none
}

pub fn render_note_page_with_bin(path string, page_no int, preview_root string, note_bin_name string) ?string {
	if page_no < 1 || !os.is_file(path) {
		return none
	}
	digest := hash_file_blake3(path) or { return none }
	key := hash_bytes_blake3(path.bytes())
	dir := os.join_path(preview_root, 'note-pages', '${key}-${digest[..12]}')
	os.mkdir_all(dir) or { return none }
	output := os.join_path(dir, 'page-${page_no}.png')
	if os.is_file(output) {
		return output
	}
	ok := run_cmd_status(resolve_note_bin(note_bin_name), [
		'render',
		path,
		'-p',
		'${page_no}',
		'-o',
		output,
		'--scale-to',
		'900',
	])
	if ok && os.is_file(output) {
		return output
	}
	return none
}

pub fn render_document_preview(path string, page_no int, preview_root string, note_binary string) ?string {
	p := if page_no > 0 { page_no } else { 1 }
	return match domain.file_ext_lower(path) {
		'pdf' { render_pdf_page(path, p, preview_root) }
		'scrvn', 'xopp', 'rnote', 'svgz' { render_note_page_with_bin(path, p, preview_root, note_binary) }
		'epub' { render_epub_cover(path, preview_root) }
		'docx', 'pptx', 'xlsx', 'odt', 'ods', 'odp', 'odg', 'odf' { render_office_thumbnail(path, preview_root) }
		else { none }
	}
}
