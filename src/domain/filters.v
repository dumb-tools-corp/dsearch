module domain

import time

pub struct ParsedQuery {
pub mut:
	raw                string
	text               string
	types              []string
	excluded_types     []string
	sources            []string
	excluded_sources   []string
	after_raw          string
	has_after          bool
	after_timestamp    i64
	after_date_prefix  string
	before_raw         string
	has_before         bool
	before_timestamp   i64
	before_date_prefix string
}

pub fn parse_after_value(raw string) ?(i64, string) {
	parts := raw.split('-')
	if parts.len < 1 || parts.len > 3 {
		return none
	}
	year := parts[0].int()
	month := if parts.len >= 2 { parts[1].int() } else { 1 }
	day := if parts.len == 3 { parts[2].int() } else { 1 }
	if year < 1970 || (parts.len == 1 && parts[0].len != 4) || month < 1 || month > 12 || day < 1
		|| day > 31 {
		return none
	}
	t := time.new(year: year, month: month, day: day)
	return t.unix(), '${year:04d}-${month:02d}-${day:02d}'
}

pub fn parse_query(raw string) ParsedQuery {
	mut parsed := ParsedQuery{
		raw: raw.trim_space()
	}
	mut free_tokens := []string{}
	for token in raw.fields() {
		lower := token.to_lower()
		if lower.starts_with('-type:') || lower.starts_with('-filetype:') || lower.starts_with('-ext:') {
			for part in lower.all_after(':').split(',') {
				clean := part.trim_space().trim_left('.')
				if clean.len > 0 && clean !in parsed.excluded_types {
					parsed.excluded_types << clean
				}
			}
		} else if lower.starts_with('type:') || lower.starts_with('filetype:') || lower.starts_with('ext:') {
			for part in lower.all_after(':').split(',') {
				clean := part.trim_space().trim_left('.')
				if clean.len > 0 && clean !in parsed.types {
					parsed.types << clean
				}
			}
		} else if lower.starts_with('-source:') {
			for part in lower.all_after(':').split(',') {
				clean := part.trim_space()
				if clean.len > 0 && clean !in parsed.excluded_sources {
					parsed.excluded_sources << clean
				}
			}
		} else if lower.starts_with('source:') {
			for part in lower.all_after(':').split(',') {
				clean := part.trim_space()
				if clean.len > 0 && clean !in parsed.sources {
					parsed.sources << clean
				}
			}
		} else if lower.starts_with('-in:') {
			val := lower.all_after(':').trim_space()
			mapped := if val in ['files', 'file'] { 'file' } else { val }
			if mapped.len > 0 && mapped !in parsed.excluded_sources {
				parsed.excluded_sources << mapped
			}
		} else if lower.starts_with('in:') {
			val := lower.all_after(':').trim_space()
			mapped := if val in ['files', 'file'] { 'file' } else { val }
			if mapped.len > 0 && mapped !in parsed.sources {
				parsed.sources << mapped
			}
		} else if lower.starts_with('after:') {
			val := lower.all_after(':').trim_space()
			if ts, prefix := parse_after_value(val) {
				parsed.after_raw = val
				parsed.has_after = true
				parsed.after_timestamp = ts
				parsed.after_date_prefix = prefix
			}
		} else if lower.starts_with('before:') {
			val := lower.all_after(':').trim_space()
			if ts, prefix := parse_after_value(val) {
				parsed.before_raw = val
				parsed.has_before = true
				parsed.before_timestamp = ts
				parsed.before_date_prefix = prefix
			}
		} else {
			free_tokens << token
		}
	}
	parsed.text = free_tokens.join(' ')
	return parsed
}

pub fn (q &ParsedQuery) has_filters() bool {
	return q.types.len > 0 || q.excluded_types.len > 0 || q.sources.len > 0
		|| q.excluded_sources.len > 0 || q.has_after || q.has_before
}

pub fn (q &ParsedQuery) allows_images() bool {
	if q.excluded_types.any(it in ['image', 'img', 'images'])
		|| q.excluded_sources.any(it in ['image', 'images']) {
		return false
	}
	type_ok := q.types.len == 0
		|| q.types.any(it in ['image', 'img', 'images', 'file', 'png', 'jpg', 'jpeg', 'webp',
			'gif', 'bmp'])
	src_ok := q.sources.len == 0 || q.sources.any(it !in ['doc', 'docs', 'dir', 'dirs'])
	return type_ok && src_ok
}

fn match_type_token(t string, path string, source string, ext string) bool {
	return match t {
		'image', 'img', 'images' { source == 'image' || is_image_extension(path) }
		'doc', 'docs', 'document' { source == 'doc' }
		'note', 'notes', 'handwriting' { source == 'note' || ext in ['scrvn', 'xopp', 'rnote', 'svgz', 'excalidraw'] }
		'event', 'events', 'calendar', 'cal', 'ics' { source == 'event' || ext in ['ics', 'ical'] }
		'contact', 'contacts', 'vcard', 'vcf' { source == 'contact' || ext in ['vcf', 'vcard'] }
		'ebook', 'book', 'books' { ext == 'epub' }
		'wiki', 'zim' { ext == 'zim' }
		'html', 'web' { ext in ['html', 'htm', 'xhtml'] }
		'office' { ext in ['docx', 'pptx', 'xlsx', 'odt', 'ods', 'odp', 'odg', 'odf'] }
		'slides', 'slide', 'presentation' { ext in ['pptx', 'odp'] }
		'dir', 'folder' { source == 'dir' }
		'file' { true }
		else { ext == t }
	}
}

fn match_source_token(s string, path_low string, src_low string) bool {
	return match s {
		'file', 'files' { src_low in ['file', 'doc', 'image', 'dir'] }
		'doc', 'docs' { src_low == 'doc' }
		'image', 'images' { src_low == 'image' }
		'event', 'calendar' { src_low == 'event' }
		'contact', 'contacts' { src_low == 'contact' }
		'note', 'notes' { src_low == 'note' }
		'dir', 'dirs' { src_low == 'dir' }
		else { src_low == s || path_low.contains(s) }
	}
}

pub fn (q &ParsedQuery) matches_file(path string, source string, mtime i64) bool {
	if q.has_after || q.has_before {
		mtime_sec := if mtime > 100_000_000_000 { mtime / 1_000_000_000 } else { mtime }
		if q.has_after && (mtime_sec <= 0 || mtime_sec < q.after_timestamp) {
			return false
		}
		if q.has_before && (mtime_sec <= 0 || mtime_sec >= q.before_timestamp) {
			return false
		}
	}
	if q.types.len > 0 || q.excluded_types.len > 0 {
		ext := file_ext_lower(path)
		if q.types.len > 0 && !q.types.any(match_type_token(it, path, source, ext)) {
			return false
		}
		if q.excluded_types.any(match_type_token(it, path, source, ext)) {
			return false
		}
	}
	if q.sources.len > 0 || q.excluded_sources.len > 0 {
		path_low := path.to_lower()
		src_low := source.to_lower()
		if q.sources.len > 0 && !q.sources.any(match_source_token(it, path_low, src_low)) {
			return false
		}
		if q.excluded_sources.any(match_source_token(it, path_low, src_low)) {
			return false
		}
	}
	return true
}
