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
fn (s &WalkDirScanner) walk_dir_buf(mut path_buf &u8, dir_len int, depth int, max_depth int, max_results int, mut found []domain.FileEntry) {
	if depth > max_depth || found.len >= max_results {
		return
	}
	dir_handle := C.dsearch_opendir(&char(path_buf))
	if dir_handle == unsafe { nil } {
		return
	}
	defer {
		C.dsearch_closedir(dir_handle)
	}
	mut ent := C.DsearchDirEntry{
		name: unsafe { nil }
	}
	mut st := C.DsearchStatNs{}
	for C.dsearch_readdir(dir_handle, &ent) != 0 {
		if found.len >= max_results {
			break
		}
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
			s.walk_dir_buf(mut path_buf, full_len, depth + 1, max_depth, max_results, mut found)
		}
	}
	unsafe {
		path_buf[dir_len] = 0
	}
}

fn (s &WalkDirScanner) scan_single_root(root string, max_depth int, max_results int) []domain.FileEntry {
	init_cap := if max_results > 0 && max_results < 2048 { max_results } else { 2048 }
	mut found := []domain.FileEntry{cap: init_cap}
	clean := root.trim_right('/')
	if clean.len == 0 || clean.len >= max_scan_path_bytes || !os.is_dir(clean) {
		return found
	}
	mut path_buf := unsafe { vcalloc(max_scan_path_bytes) }
	if path_buf == unsafe { nil } {
		return found
	}
	defer {
		unsafe { free(path_buf) }
	}
	unsafe {
		vmemcpy(path_buf, clean.str, clean.len)
		path_buf[clean.len] = 0
	}
	s.walk_dir_buf(mut path_buf, clean.len, 1, max_depth, max_results, mut found)
	return found
}

pub fn (s &WalkDirScanner) scan(max_depth int, max_results int) []domain.FileEntry {
	if s.roots.len <= 1 {
		return if s.roots.len == 1 {
			s.scan_single_root(s.roots[0], max_depth, max_results)
		} else {
			[]domain.FileEntry{}
		}
	}
	// Walk all configured roots concurrently (each worker owns its own 4 KB path buffer).
	mut tasks := []thread []domain.FileEntry{cap: s.roots.len}
	for root in s.roots {
		tasks << spawn fn (sc &WalkDirScanner, r string, md int, mr int) []domain.FileEntry {
			return sc.scan_single_root(r, md, mr)
		}(s, root, max_depth, max_results)
	}
	init_cap := if max_results > 0 && max_results < 4096 { max_results } else { 4096 }
	mut found := []domain.FileEntry{cap: init_cap}
	for t in tasks {
		part := t.wait()
		for e in part {
			if found.len >= max_results {
				return found
			}
			found << e
		}
	}
	return found
}
