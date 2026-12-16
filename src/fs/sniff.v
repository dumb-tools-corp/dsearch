module fs

import crypto.blake3
import encoding.hex
import os
import config
import domain

pub const max_extract_bytes = u64(100 * 1024 * 1024)
pub const max_text_chars = 1_000_000

pub enum FileKind {
	binary
	plain_text
	html
	pdf
	note
	zip_doc
	zim
	calendar
	contact
	image
}

// Content-based sniffing via magic bytes + UTF-8 heuristic (no giant hardcoded extension lists!).
pub fn sniff_file_kind(path string, size u64, notes &config.NotesIndexingConfig, docs &config.DocumentIndexingConfig) FileKind {
	if size == 0 {
		return .binary
	}
	ext := domain.file_ext_lower(path)
	if notes.enabled && notes.matches_extension(ext) {
		return .note
	}
	mut f := os.open(path) or { return .binary }
	defer {
		f.close()
	}
	mut buf := []u8{len: 2048}
	n := f.read(mut buf) or { return .binary }
	if n == 0 {
		return .binary
	}
	head := unsafe { buf[..n] }

	// 1. Magic-byte containers & images.
	if n >= 5 && head[0] == `%` && head[1] == `P` && head[2] == `D` && head[3] == `F` && head[4] == `-` {
		return .pdf
	}
	if n >= 4 && head[0] == `Z` && head[1] == `I` && head[2] == `M` && head[3] == 0x04 {
		return if docs.enabled && docs.zim { .zim } else { .binary }
	}
	if is_image_magic(head) {
		return .image
	}
	if n >= 4 && head[0] == 0x50 && head[1] == 0x4b && head[2] == 0x03 && head[3] == 0x04 {
		return if docs.matches_extension(ext) { .zip_doc } else { .binary }
	}
	if size > max_extract_bytes {
		return .binary
	}

	// 2. UTF-8 / printable text heuristic (same strategy as git/ripgrep: zero NULs, <2% control bytes).
	mut ctrl := 0
	for b in head {
		if b == 0 {
			return .binary
		}
		if b < 0x20 && b !in [u8(`\t`), `\n`, `\r`, 0x0c] {
			ctrl++
		}
	}
	if ctrl * 50 > n {
		return .binary
	}

	// 3. Detect calendar (.ics), contacts (.vcf), and HTML by content or extension.
	sample := head[..if n < 512 { n } else { 512 }].bytestr().to_lower()
	if docs.enabled && docs.pim {
		if ext in ['ics', 'ical', 'ifb'] || sample.contains('begin:vcalendar') {
			return .calendar
		}
		if ext in ['vcf', 'vcard'] || sample.contains('begin:vcard') {
			return .contact
		}
	}
	if ext in ['html', 'htm', 'xhtml'] || sample.contains('<!doctype html')
		|| sample.contains('<html') {
		return .html
	}
	return .plain_text
}

fn is_image_magic(h []u8) bool {
	if h.len < 4 {
		return false
	}
	// PNG, JPEG, GIF, BMP, WEBP
	return (h.len >= 8 && h[0] == 0x89 && h[1] == `P` && h[2] == `N` && h[3] == `G`)
		|| (h[0] == 0xff && h[1] == 0xd8 && h[2] == 0xff)
		|| (h[0] == `G` && h[1] == `I` && h[2] == `F` && h[3] == `8`)
		|| (h[0] == `B` && h[1] == `M`)
		|| (h.len >= 12 && h[0] == `R` && h[1] == `I` && h[2] == `F` && h[3] == `F` && h[8] == `W`
			&& h[9] == `E` && h[10] == `B` && h[11] == `P`)
}

pub fn is_note_document_path(path string) bool {
	return domain.file_ext_lower(path) in ['scrvn', 'xopp', 'rnote', 'svgz']
}

pub fn is_office_document_path(path string) bool {
	return domain.file_ext_lower(path) in ['epub', 'docx', 'pptx', 'xlsx', 'odt', 'ods', 'odp',
		'odg', 'odf']
}

pub fn is_plain_text_path(path string) bool {
	ext := domain.file_ext_lower(path)
	return ext !in ['pdf', 'zim', 'ics', 'ical', 'vcf', 'vcard', 'epub', 'docx', 'pptx', 'xlsx',
		'odt', 'ods', 'odp', 'odg', 'odf', 'scrvn', 'xopp', 'rnote', 'svgz', 'png', 'jpg', 'jpeg',
		'webp', 'gif', 'bmp']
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

pub fn run_cmd_stdout(bin string, args []string) ?string {
	mut p := os.new_process(os.find_abs_path_of_executable(bin) or { bin })
	p.set_args(args)
	p.set_redirect_stdio()
	p.run()
	out := p.stdout_slurp()
	p.wait()
	code := p.code
	p.close()
	return if code == 0 { out } else { none }
}

pub fn run_cmd_status(bin string, args []string) bool {
	return run_cmd_stdout(bin, args) != none
}

pub fn preview_cache_key(path string) ?string {
	if !os.is_file(path) {
		return none
	}
	digest := hash_file_blake3(path) or { return none }
	return '${hash_bytes_blake3(path.bytes())}-${digest[..12]}'
}
