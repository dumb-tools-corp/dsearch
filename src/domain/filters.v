module domain

import time

const doc_exts = ['pdf', 'md', 'markdown', 'txt', 'docx', 'pptx', 'xlsx', 'odt', 'ods', 'odp',
	'odg', 'odf', 'rtf', 'org', 'rst', 'tex', 'epub', 'csv', 'scrvn', 'xopp', 'rnote', 'svgz']
const note_exts = ['scrvn', 'xopp', 'rnote', 'svgz']
const office_exts = ['docx', 'pptx', 'xlsx', 'odt', 'ods', 'odp', 'odg', 'odf']
const slide_exts = ['pptx', 'odp']
const code_exts = ['rs', 'py', 'js', 'mjs', 'cjs', 'ts', 'tsx', 'jsx', 'c', 'h', 'cc', 'cpp',
	'hpp', 'go', 'java', 'kt', 'rb', 'php', 'sh', 'bash', 'zsh', 'fish', 'toml', 'yaml', 'yml',
	'json', 'html', 'css', 'scss', 'sql', 'nix', 'lua', 'zig', 'swift', 'v', 'odin']

pub struct ParsedQuery {
pub mut:
	raw               string
	text              string
	types             []string
	sources           []string
	after_raw         string
	has_after         bool
	after_timestamp   i64
	after_date_prefix string
}

pub fn parse_after_value(raw string) ?(i64, string) {
	parts := raw.split('-')
	mut year := 0
	mut month := 1
	mut day := 1
	match parts.len {
		1 {
			year = parts[0].int()
			if year < 1970 || parts[0].len != 4 {
				return none
			}
		}
		2 {
			year = parts[0].int()
			month = parts[1].int()
			if year < 1970 || month < 1 || month > 12 {
				return none
			}
		}
		3 {
			year = parts[0].int()
			month = parts[1].int()
			day = parts[2].int()
			if year < 1970 || month < 1 || month > 12 || day < 1 || day > 31 {
				return none
			}
		}
		else {
			return none
		}
	}
	t := time.new(year: year, month: month, day: day, hour: 0, minute: 0, second: 0)
	prefix := '${year:04d}-${month:02d}-${day:02d}'
	return t.unix(), prefix
}

pub fn parse_query(raw string) ParsedQuery {
	mut parsed := ParsedQuery{
		raw: raw.trim_space()
	}
	mut free_tokens := []string{}
	for token in raw.fields() {
		lower := token.to_lower()
		if lower.starts_with('type:') || lower.starts_with('filetype:') || lower.starts_with('ext:') {
			val := lower.all_after(':')
			for part in val.split(',') {
				clean := part.trim_space().trim_left('.')
				if clean.len > 0 && clean !in parsed.types {
					parsed.types << clean
				}
			}
		} else if lower.starts_with('source:') {
			val := lower.all_after(':')
			for part in val.split(',') {
				clean := part.trim_space()
				if clean.len > 0 && clean !in parsed.sources {
					parsed.sources << clean
				}
			}
		} else if lower.starts_with('in:') {
			val := lower.all_after(':').trim_space()
			if val in ['files', 'file'] {
				if 'file' !in parsed.sources {
					parsed.sources << 'file'
				}
			} else if val.len > 0 && val !in parsed.sources {
				parsed.sources << val
			}
		} else if lower.starts_with('after:') {
			val := lower.all_after(':').trim_space()
			if ts, prefix := parse_after_value(val) {
				parsed.after_raw = val
				parsed.has_after = true
				parsed.after_timestamp = ts
				parsed.after_date_prefix = prefix
			}
		} else {
			free_tokens << token
		}
	}
	parsed.text = free_tokens.join(' ')
	return parsed
}

pub fn (q &ParsedQuery) has_filters() bool {
	return q.types.len > 0 || q.sources.len > 0 || q.has_after
}

pub fn (q &ParsedQuery) allows_images() bool {
	mut type_allows := q.types.len == 0
	if !type_allows {
		for t in q.types {
			if t in ['image', 'img', 'images', 'file'] || t in image_exts {
				type_allows = true
				break
			}
		}
	}
	mut source_allows := q.sources.len == 0
	if !source_allows {
		for s in q.sources {
			if s !in ['doc', 'docs', 'dir', 'dirs'] {
				source_allows = true
				break
			}
		}
	}
	return type_allows && source_allows
}

pub fn (q &ParsedQuery) matches_file(path string, source string, mtime i64) bool {
	if q.has_after {
		if mtime <= 0 || mtime < q.after_timestamp {
			return false
		}
	}
	if q.types.len > 0 {
		ext := file_ext_lower(path)
		mut matched := false
		for t in q.types {
			ok := match t {
				'image', 'img', 'images' { source == 'image' || ext in image_exts }
				'doc', 'docs', 'document' { source == 'doc' || ext in doc_exts }
				'note', 'notes', 'handwriting' { ext in note_exts }
				'ebook', 'book', 'books' { ext == 'epub' }
				'office' { ext in office_exts }
				'slides', 'slide', 'presentation' { ext in slide_exts }
				'code' { ext in code_exts }
				'dir', 'folder' { source == 'dir' }
				'file' { true }
				else { ext == t }
			}
			if ok {
				matched = true
				break
			}
		}
		if !matched {
			return false
		}
	}
	if q.sources.len > 0 {
		path_low := path.to_lower()
		src_low := source.to_lower()
		mut matched := false
		for s in q.sources {
			ok := match s {
				'file', 'files' { src_low in ['file', 'doc', 'image', 'dir'] }
				'doc', 'docs' { src_low == 'doc' }
				'image', 'images' { src_low == 'image' }
				'dir', 'dirs' { src_low == 'dir' }
				else { src_low == s || path_low.contains(s) }
			}
			if ok {
				matched = true
				break
			}
		}
		if !matched {
			return false
		}
	}
	return true
}
