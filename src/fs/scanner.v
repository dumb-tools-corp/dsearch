module fs

import os
import domain

#include <sys/stat.h>
#include "@VMODROOT/src/fs/stat_ns.h"

struct C.DsearchStatNs {
	mtime_ns   i64
	size       u64
	dev        u64
	ino        u64
	is_dir     int
	is_symlink int
}

struct C.DsearchDirEntry {
	name       &char
	name_len   int
	is_symlink int
}

fn C.dsearch_lstat_ns(path &char, out &C.DsearchStatNs) int
fn C.dsearch_opendir(path &char) voidptr
fn C.dsearch_closedir(d voidptr)
fn C.dsearch_readdir(d voidptr, out &C.DsearchDirEntry) int

const max_scan_path_bytes = 4096

pub struct ScanResult {
pub mut:
	entries   []domain.FileEntry
	truncated bool
}

struct IgnoreRule {
	base_dir string
	pattern  string
	dir_only bool
	anchored bool
}

pub fn load_ignore_rules(dir string) []IgnoreRule {
	ignore_path := os.join_path(dir, '.dsearchignore')
	if !os.is_file(ignore_path) {
		return []IgnoreRule{}
	}
	raw := os.read_file(ignore_path) or { return []IgnoreRule{} }
	clean_dir := dir.trim_right('/')
	mut rules := []IgnoreRule{}
	for line in raw.split_into_lines() {
		mut pat := line.trim_space()
		if pat.len == 0 || pat.starts_with('#') {
			continue
		}
		mut dir_only := false
		if pat.ends_with('/') {
			dir_only = true
			pat = pat.trim_right('/')
		}
		mut anchored := false
		if pat.starts_with('/') {
			anchored = true
			pat = pat.trim_left('/')
		} else if pat.contains('/') {
			anchored = true
		}
		if pat.len == 0 {
			continue
		}
		rules << IgnoreRule{
			base_dir: clean_dir
			pattern:  pat
			dir_only: dir_only
			anchored: anchored
		}
	}
	return rules
}

fn glob_match(pattern string, text string) bool {
	mut pi, mut ti := 0, 0
	mut star_p, mut star_t := -1, -1
	for ti < text.len {
		if pi < pattern.len && (pattern[pi] == `?` || pattern[pi] == text[ti]) {
			pi++
			ti++
		} else if pi < pattern.len && pattern[pi] == `*` {
			star_p = pi
			star_t = ti
			pi++
		} else if star_p >= 0 {
			pi = star_p + 1
			star_t++
			ti = star_t
		} else {
			return false
		}
	}
	for pi < pattern.len && pattern[pi] == `*` {
		pi++
	}
	return pi == pattern.len
}

fn matches_ignore_rules(rules []IgnoreRule, full_path string, name string, is_dir bool) bool {
	for r in rules {
		if r.dir_only && !is_dir {
			continue
		}
		if r.anchored {
			prefix := if r.base_dir.len > 0 { '${r.base_dir}/' } else { '' }
			if full_path.starts_with(prefix) {
				rel := full_path[prefix.len..]
				if glob_match(r.pattern, rel) {
					return true
				}
			}
		} else if glob_match(r.pattern, name) {
			return true
		}
	}
	return false
}

pub fn stat_file_entry(path string) ?domain.FileEntry {
	mut st := C.DsearchStatNs{}
	if C.dsearch_lstat_ns(&char(path.str), &st) != 0 || st.is_symlink != 0 {
		return none
	}
	is_dir := st.is_dir != 0
	return domain.FileEntry{
		path:   path
		mtime:  st.mtime_ns
		size:   if is_dir { u64(0) } else { st.size }
		is_dir: is_dir
		dev:    st.dev
		ino:    st.ino
	}
}

@[heap]
pub struct WalkDirScanner {
	roots                []string
	excluded_directories map[string]bool
	excluded_extensions  map[string]bool
	include_hidden       bool
}

pub fn new_scanner(roots []string, excluded_directories []string, excluded_extensions []string, include_hidden bool) WalkDirScanner {
	mut dirs := map[string]bool{}
	for d in excluded_directories {
		dirs[d] = true
	}
	mut exts := map[string]bool{}
	for e in excluded_extensions {
		exts[e.trim_left('.').to_lower()] = true
	}
	return WalkDirScanner{
		roots:                roots
		excluded_directories: dirs
		excluded_extensions:  exts
		include_hidden:       include_hidden
	}
}

pub fn (s &WalkDirScanner) is_path_excluded(path string, is_dir bool) bool {
	clean := path.trim_right('/')
	if clean.len == 0 {
		return true
	}
	mut matched_root := ''
	for r in s.roots {
		rc := r.trim_right('/')
		if clean == rc || clean.starts_with('${rc}/') {
			matched_root = rc
			break
		}
	}
	rel := if matched_root.len > 0 && clean.len > matched_root.len {
		clean[matched_root.len + 1..]
	} else {
		os.base(clean)
	}
	parts := rel.split('/')
	mut rules := []IgnoreRule{}
	if matched_root.len > 0 {
		rules << load_ignore_rules(matched_root)
	}
	mut cur := matched_root
	for idx, comp in parts {
		if comp.len == 0 {
			continue
		}
		comp_is_dir := is_dir || idx + 1 < parts.len
		if !s.include_hidden && comp.starts_with('.') {
			return true
		}
		if s.excluded_directories[comp] {
			return true
		}
		if cur.len > 0 {
			cur = '${cur}/${comp}'
		} else {
			cur = comp
		}
		if rules.len > 0 && matches_ignore_rules(rules, cur, comp, comp_is_dir) {
			return true
		}
		if comp_is_dir && idx + 1 < parts.len && matched_root.len > 0 {
			local := load_ignore_rules(cur)
			if local.len > 0 {
				rules << local
			}
		}
	}
	if !is_dir {
		ext := domain.file_ext_lower(clean)
		if ext.len > 0 && s.excluded_extensions[ext] {
			return true
		}
	}
	return false
}

@[inline]
fn (s &WalkDirScanner) is_ext_excluded(name_ptr &u8, name_len int) bool {
	if s.excluded_extensions.len == 0 || name_len < 2 {
		return false
	}
	mut dot := -1
	for i := name_len - 1; i > 0; i-- {
		if unsafe { name_ptr[i] } == `.` {
			dot = i
			break
		}
	}
	if dot <= 0 || dot + 1 >= name_len {
		return false
	}
	ext_len := name_len - dot - 1
	if ext_len > 32 {
		return false
	}
	mut ext_buf := [32]u8{}
	for i := 0; i < ext_len; i++ {
		c := unsafe { name_ptr[dot + 1 + i] }
		ext_buf[i] = if c >= `A` && c <= `Z` { c + 32 } else { c }
	}
	ext_view := unsafe { tos(&ext_buf[0], ext_len) }
	return s.excluded_extensions[ext_view]
}

@[manualfree]
fn (s &WalkDirScanner) walk_dir_buf(mut path_buf &u8, dir_len int, depth int, max_depth int, max_results int, inherited_rules []IgnoreRule, mut found []domain.FileEntry, mut truncated &bool) {
	if depth > max_depth {
		return
	}
	if found.len >= max_results {
		unsafe {
			*truncated = true
		}
		return
	}
	dir_handle := C.dsearch_opendir(&char(path_buf))
	if dir_handle == unsafe { nil } {
		return
	}
	defer {
		C.dsearch_closedir(dir_handle)
	}
	dir_str := unsafe { tos(path_buf, dir_len) }
	local_rules := load_ignore_rules(dir_str)
	active_rules := if local_rules.len > 0 {
		mut merged := []IgnoreRule{cap: inherited_rules.len + local_rules.len}
		merged << inherited_rules
		merged << local_rules
		merged
	} else {
		inherited_rules
	}

	mut ent := C.DsearchDirEntry{
		name: unsafe { nil }
	}
	mut st := C.DsearchStatNs{}
	for C.dsearch_readdir(dir_handle, &ent) != 0 {
		if ent.is_symlink != 0 || ent.name_len <= 0 {
			continue
		}
		name_u8 := unsafe { &u8(ent.name) }
		if !s.include_hidden && unsafe { name_u8[0] } == `.` {
			continue
		}
		name_view := unsafe { tos(name_u8, ent.name_len) }
		if s.excluded_directories[name_view] {
			continue
		}
		full_len := dir_len + 1 + ent.name_len
		if full_len >= max_scan_path_bytes {
			continue
		}
		unsafe {
			path_buf[dir_len] = `/`
			vmemcpy(path_buf + dir_len + 1, name_u8, ent.name_len)
			path_buf[full_len] = 0
		}
		if C.dsearch_lstat_ns(&char(path_buf), &st) != 0 || st.is_symlink != 0 {
			continue
		}
		is_dir := st.is_dir != 0
		if !is_dir && s.is_ext_excluded(name_u8, ent.name_len) {
			continue
		}
		if active_rules.len > 0 {
			full_view := unsafe { tos(path_buf, full_len) }
			if matches_ignore_rules(active_rules, full_view, name_view, is_dir) {
				continue
			}
		}
		if found.len >= max_results {
			unsafe {
				*truncated = true
			}
			break
		}
		cloned_path := unsafe { tos_clone(path_buf) }
		found << domain.FileEntry{
			path:   cloned_path
			mtime:  st.mtime_ns
			size:   if is_dir { u64(0) } else { st.size }
			is_dir: is_dir
			dev:    st.dev
			ino:    st.ino
		}
		if is_dir && depth < max_depth {
			s.walk_dir_buf(mut path_buf, full_len, depth + 1, max_depth, max_results,
				active_rules, mut found, mut truncated)
		}
	}
	unsafe {
		path_buf[dir_len] = 0
	}
}

fn (s &WalkDirScanner) scan_single_root(root string, max_depth int, max_results int) ScanResult {
	init_cap := if max_results > 0 && max_results < 2048 { max_results } else { 2048 }
	mut found := []domain.FileEntry{cap: init_cap}
	mut truncated := false
	clean := root.trim_right('/')
	if clean.len == 0 || clean.len >= max_scan_path_bytes || !os.is_dir(clean) {
		return ScanResult{
			entries:   found
			truncated: false
		}
	}
	mut path_buf := unsafe { vcalloc(max_scan_path_bytes) }
	if path_buf == unsafe { nil } {
		return ScanResult{
			entries:   found
			truncated: false
		}
	}
	defer {
		unsafe { free(path_buf) }
	}
	unsafe {
		vmemcpy(path_buf, clean.str, clean.len)
		path_buf[clean.len] = 0
	}
	s.walk_dir_buf(mut path_buf, clean.len, 1, max_depth, max_results, []IgnoreRule{}, mut
		found, mut &truncated)
	return ScanResult{
		entries:   found
		truncated: truncated
	}
}

pub fn (s &WalkDirScanner) scan_with_status(max_depth int, max_results int) ScanResult {
	if s.roots.len <= 1 {
		return if s.roots.len == 1 {
			s.scan_single_root(s.roots[0], max_depth, max_results)
		} else {
			ScanResult{}
		}
	}
	// Walk all configured roots concurrently (each worker owns its own 4 KB path buffer).
	mut tasks := []thread ScanResult{cap: s.roots.len}
	for root in s.roots {
		tasks << spawn fn (sc &WalkDirScanner, r string, md int, mr int) ScanResult {
			return sc.scan_single_root(r, md, mr)
		}(s, root, max_depth, max_results)
	}
	init_cap := if max_results > 0 && max_results < 4096 { max_results } else { 4096 }
	mut found := []domain.FileEntry{cap: init_cap}
	mut truncated := false
	for t in tasks {
		part := t.wait()
		if part.truncated {
			truncated = true
		}
		for e in part.entries {
			if found.len >= max_results {
				truncated = true
				break
			}
			found << e
		}
	}
	return ScanResult{
		entries:   found
		truncated: truncated
	}
}

pub fn (s &WalkDirScanner) scan(max_depth int, max_results int) []domain.FileEntry {
	return s.scan_with_status(max_depth, max_results).entries
}
