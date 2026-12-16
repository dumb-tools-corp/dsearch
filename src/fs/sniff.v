module fs

import crypto.blake3
import encoding.hex
import os
import config
import domain

#include <fcntl.h>
#include <unistd.h>

fn C.open(pathname &char, flags int, mode u32) int
fn C.read(fd int, buf voidptr, count u64) i64
fn C.close(fd int) int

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

@[inline]
fn contains_ascii_ci(buf &u8, len int, lower_needle string) bool {
	nlen := lower_needle.len
	if nlen == 0 || nlen > len {
		return false
	}
	limit := len - nlen
	for i := 0; i <= limit; i++ {
		mut matched := true
		for j := 0; j < nlen; j++ {
			mut c := unsafe { buf[i + j] }
			if c >= `A` && c <= `Z` {
				c += 32
			}
			if c != lower_needle[j] {
				matched = false
				break
			}
		}
		if matched {
			return true
		}
	}
	return false
}

// Content-based sniffing via magic bytes + UTF-8 heuristic (zero heap allocations on hot path).
@[manualfree]
pub fn sniff_file_kind(path string, size u64, notes &config.NotesIndexingConfig, docs &config.DocumentIndexingConfig) FileKind {
	if size == 0 {
		return .binary
	}
	ext := domain.file_ext_lower(path)
	if notes.enabled && notes.matches_extension(ext) {
		return .note
	}
	fd := C.open(&char(path.str), C.O_RDONLY, 0)
	if fd < 0 {
		return .binary
	}
	mut buf := [2048]u8{}
	n := int(C.read(fd, &buf[0], 2048))
	C.close(fd)
	if n <= 0 {
		return .binary
	}

	// 1. Magic-byte containers & images.
	if n >= 5 && buf[0] == `%` && buf[1] == `P` && buf[2] == `D` && buf[3] == `F` && buf[4] == `-` {
		return .pdf
	}
	if n >= 4 && buf[0] == `Z` && buf[1] == `I` && buf[2] == `M` && buf[3] == 0x04 {
		return if docs.enabled && docs.zim { .zim } else { .binary }
	}
	if is_image_magic_ptr(&buf[0], n) {
		return .image
	}
	if n >= 4 && buf[0] == 0x50 && buf[1] == 0x4b && buf[2] == 0x03 && buf[3] == 0x04 {
		return if docs.matches_extension(ext) { .zip_doc } else { .binary }
	}
	if size > max_extract_bytes {
		return .binary
	}

	// 2. UTF-8 / printable text heuristic (same strategy as git/ripgrep: zero NULs, <2% control bytes).
	mut ctrl := 0
	for i := 0; i < n; i++ {
		b := buf[i]
		if b == 0 {
			return .binary
		}
		if b < 0x20 && b != `\t` && b != `\n` && b != `\r` && b != 0x0c {
			ctrl++
		}
	}
	if ctrl * 50 > n {
		return .binary
	}

	// 3. Detect calendar (.ics), contacts (.vcf), and HTML by content or extension.
	sample_len := if n < 512 { n } else { 512 }
	if docs.enabled && docs.pim {
		if ext in ['ics', 'ical', 'ifb'] || contains_ascii_ci(&buf[0], sample_len, 'begin:vcalendar') {
			return .calendar
		}
		if ext in ['vcf', 'vcard'] || contains_ascii_ci(&buf[0], sample_len, 'begin:vcard') {
			return .contact
		}
	}
	if ext in ['html', 'htm', 'xhtml'] || contains_ascii_ci(&buf[0], sample_len, '<!doctype html')
		|| contains_ascii_ci(&buf[0], sample_len, '<html') {
		return .html
	}
	return .plain_text
}

@[inline]
fn is_image_magic_ptr(h &u8, len int) bool {
	if len < 4 {
		return false
	}
	// PNG, JPEG, GIF, BMP, WEBP
	return unsafe {
		(len >= 8 && h[0] == 0x89 && h[1] == `P` && h[2] == `N` && h[3] == `G`)
			|| (h[0] == 0xff && h[1] == 0xd8 && h[2] == 0xff)
			|| (h[0] == `G` && h[1] == `I` && h[2] == `F` && h[3] == `8`)
			|| (h[0] == `B` && h[1] == `M`)
			|| (len >= 12 && h[0] == `R` && h[1] == `I` && h[2] == `F` && h[3] == `F` && h[8] == `W`
				&& h[9] == `E` && h[10] == `B` && h[11] == `P`)
	}
}

pub fn is_note_document_path(path string) bool {
	return domain.file_ext_lower(path) in ['scrvn', 'xopp', 'rnote', 'svgz', 'excalidraw']
}

pub fn is_office_document_path(path string) bool {
	return domain.file_ext_lower(path) in ['epub', 'docx', 'pptx', 'xlsx', 'odt', 'ods', 'odp',
		'odg', 'odf']
}

pub fn is_plain_text_path(path string) bool {
	ext := domain.file_ext_lower(path)
	return ext !in ['pdf', 'zim', 'ics', 'ical', 'vcf', 'vcard', 'epub', 'docx', 'pptx', 'xlsx',
		'odt', 'ods', 'odp', 'odg', 'odf', 'scrvn', 'xopp', 'rnote', 'svgz', 'excalidraw', 'png',
		'jpg', 'jpeg',
		'webp', 'gif', 'bmp']
}

@[manualfree]
pub fn hash_file_blake3(path string) !string {
	fd := C.open(&char(path.str), C.O_RDONLY, 0)
	if fd < 0 {
		return error('failed to open ${path}')
	}
	defer {
		C.close(fd)
	}
	mut hasher := blake3.Digest.new_hash()!
	buf_size := 64 * 1024
	raw := unsafe { malloc_noscan(buf_size) }
	if raw == unsafe { nil } {
		return error('out of memory allocating hash buffer')
	}
	defer {
		unsafe { free(raw) }
	}
	for {
		n := int(C.read(fd, raw, u64(buf_size)))
		if n <= 0 {
			break
		}
		chunk := unsafe { raw.vbytes(n) }
		hasher.write(chunk)!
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
