module fs

import os
import domain

// Unfold RFC 5545 / RFC 6350 continuation lines (CRLF/LF followed by space or tab).
fn unfold_pim_lines(raw string) []string {
	norm := raw.replace('\r\n', '\n').replace('\r', '\n')
	mut out := []string{}
	for line in norm.split('\n') {
		if line.len > 0 && (line[0] == ` ` || line[0] == `\t`) && out.len > 0 {
			out[out.len - 1] += line[1..]
		} else if line.trim_space().len > 0 {
			out << line
		}
	}
	return out
}

fn unescape_pim(s string) string {
	return s.replace('\\n', ' ').replace('\\N', ' ').replace('\\,', ',').replace('\\;', ';').replace('\\\\',
		'\\').trim_space()
}

fn pim_prop(line string) (string, string) {
	colon := line.index(':') or { return '', '' }
	left := line[..colon]
	val := unescape_pim(line[colon + 1..])
	name := left.all_before(';').all_after('.').to_upper().trim_space()
	return name, val
}

pub fn format_ics_dt(raw string) string {
	s := raw.trim_space()
	if s.len >= 13 && s[8] == `T` {
		return '${s[0..4]}-${s[4..6]}-${s[6..8]} ${s[9..11]}:${s[11..13]}'
	}
	if s.len >= 8 && s[0].is_digit() && s[7].is_digit() {
		return '${s[0..4]}-${s[4..6]}-${s[6..8]}'
	}
	return s
}

fn clean_mailto(s string) string {
	low := s.to_lower()
	return if low.starts_with('mailto:') { s[7..].trim_space() } else { s.trim_space() }
}

pub fn extract_ics_entries(path string) []ExtractedPage {
	raw := os.read_file(path) or { return [] }
	lines := unfold_pim_lines(raw)
	mut pages := []ExtractedPage{}
	mut in_block := ''
	mut summary, mut dtstart, mut dtend, mut location, mut desc := '', '', '', '', ''
	mut organizer, mut status, mut categories := '', '', ''
	mut attendees := []string{}

	for line in lines {
		up := line.trim_space().to_upper()
		if up == 'BEGIN:VEVENT' || up == 'BEGIN:VTODO' {
			in_block = if up == 'BEGIN:VEVENT' { 'Event' } else { 'Todo' }
			summary, dtstart, dtend, location, desc, organizer, status, categories = '', '', '', '', '', '', '', ''
			attendees.clear()
			continue
		}
		if up == 'END:VEVENT' || up == 'END:VTODO' {
			if in_block.len > 0 {
				mut parts := []string{}
				if summary.len > 0 {
					parts << '[${in_block}] ${summary}'
				} else {
					parts << '[${in_block}]'
				}
				if dtstart.len > 0 {
					when := if dtend.len > 0 && dtend != dtstart {
						'${dtstart} - ${dtend}'
					} else {
						dtstart
					}
					parts << 'When: ${when}'
				}
				if location.len > 0 {
					parts << 'Where: ${location}'
				}
				if organizer.len > 0 {
					parts << 'Organizer: ${organizer}'
				}
				if attendees.len > 0 {
					parts << 'Attendees: ${attendees.join(', ')}'
				}
				if categories.len > 0 {
					parts << 'Tags: ${categories}'
				}
				if status.len > 0 {
					parts << 'Status: ${status}'
				}
				if desc.len > 0 {
					parts << desc
				}
				body := domain.take_runes(parts.join(' | '), 16_000)
				if body.trim_space().len > 0 {
					pages << ExtractedPage{
						page_no: pages.len + 1
						body:    body
					}
				}
			}
			in_block = ''
			continue
		}
		if in_block.len == 0 {
			continue
		}
		k, v := pim_prop(line)
		if v.len == 0 {
			continue
		}
		match k {
			'SUMMARY' { summary = v }
			'DTSTART' { dtstart = format_ics_dt(v) }
			'DTEND', 'DUE' { dtend = format_ics_dt(v) }
			'LOCATION' { location = v }
			'DESCRIPTION' { desc = v }
			'ORGANIZER' { organizer = clean_mailto(v) }
			'ATTENDEE' { attendees << clean_mailto(v) }
			'CATEGORIES' { categories = v }
			'STATUS' { status = v }
			else {}
		}
	}
	return pages
}

pub fn extract_vcf_entries(path string) []ExtractedPage {
	raw := os.read_file(path) or { return [] }
	lines := unfold_pim_lines(raw)
	mut pages := []ExtractedPage{}
	mut in_card := false
	mut fn_name, mut n_name, mut nick, mut org, mut title, mut bday, mut note := '', '', '', '', '', '', ''
	mut emails := []string{}
	mut tels := []string{}
	mut addrs := []string{}
	mut urls := []string{}

	for line in lines {
		up := line.trim_space().to_upper()
		if up == 'BEGIN:VCARD' {
			in_card = true
			fn_name, n_name, nick, org, title, bday, note = '', '', '', '', '', '', ''
			emails.clear()
			tels.clear()
			addrs.clear()
			urls.clear()
			continue
		}
		if up == 'END:VCARD' {
			if in_card {
				name := if fn_name.len > 0 { fn_name } else { n_name.replace(';', ' ').trim_space() }
				mut parts := []string{}
				if name.len > 0 {
					parts << '[Contact] ${name}'
				} else {
					parts << '[Contact]'
				}
				if nick.len > 0 {
					parts << 'AKA: ${nick}'
				}
				if org.len > 0 || title.len > 0 {
					org_clean := org.replace(';', ' ').trim_space()
					role := if org_clean.len > 0 && title.len > 0 {
						'${org_clean} (${title})'
					} else if org_clean.len > 0 {
						org_clean
					} else {
						title
					}
					parts << 'Org: ${role}'
				}
				if emails.len > 0 {
					parts << 'Email: ${emails.join(', ')}'
				}
				if tels.len > 0 {
					parts << 'Tel: ${tels.join(', ')}'
				}
				if addrs.len > 0 {
					parts << 'Address: ${addrs.join('; ')}'
				}
				if urls.len > 0 {
					parts << 'URL: ${urls.join(', ')}'
				}
				if bday.len > 0 {
					parts << 'Birthday: ${bday}'
				}
				if note.len > 0 {
					parts << note
				}
				body := domain.take_runes(parts.join(' | '), 16_000)
				if body.trim_space().len > 0 {
					pages << ExtractedPage{
						page_no: pages.len + 1
						body:    body
					}
				}
			}
			in_card = false
			continue
		}
		if !in_card {
			continue
		}
		k, v := pim_prop(line)
		if v.len == 0 {
			continue
		}
		match k {
			'FN' { fn_name = v }
			'N' { n_name = v }
			'NICKNAME' { nick = v }
			'ORG' { org = v }
			'TITLE', 'ROLE' { title = v }
			'EMAIL' { emails << v }
			'TEL' { tels << v }
			'ADR' {
				clean := v.split(';').filter(it.trim_space().len > 0).join(', ')
				if clean.len > 0 {
					addrs << clean
				}
			}
			'URL' { urls << v }
			'BDAY' { bday = format_ics_dt(v) }
			'NOTE' { note = v }
			else {}
		}
	}
	return pages
}
