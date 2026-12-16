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

fn C.dsearch_lstat_ns(path &char, out &C.DsearchStatNs) int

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
		roots: roots
		excluded_directories: dirs
		excluded_extensions: exts
		include_hidden: include_hidden
	}
}

fn (s &WalkDirScanner) should_skip_name(name string) bool {
	return name.len == 0 || (!s.include_hidden && name.starts_with('.'))
		|| s.excluded_directories[name]
}

fn stat_entry(path string) ?domain.FileEntry {
	mut st := C.DsearchStatNs{}
	if C.dsearch_lstat_ns(&char(path.str), &st) != 0 {
		return none
	}
	if st.is_symlink != 0 {
		return none
	}
	is_dir := st.is_dir != 0
	return domain.FileEntry{
		path: path
		mtime: st.mtime_ns
		size: if is_dir { u64(0) } else { st.size }
		is_dir: is_dir
		dev: st.dev
		ino: st.ino
	}
}

fn (s &WalkDirScanner) walk_dir(dir string, depth int, max_depth int, max_results int, mut found []domain.FileEntry) {
	if depth > max_depth || found.len >= max_results {
		return
	}
	names := os.ls(dir) or { return }
	for name in names {
		if found.len >= max_results {
			return
		}
		if s.should_skip_name(name) {
			continue
		}
		full := os.join_path(dir, name)
		entry := stat_entry(full) or { continue }
		if !entry.is_dir {
			ext := domain.file_ext_lower(full)
			if ext.len > 0 && s.excluded_extensions[ext] {
				continue
			}
		}
		found << entry
		if entry.is_dir && depth < max_depth {
			s.walk_dir(full, depth + 1, max_depth, max_results, mut found)
		}
	}
}

pub fn (s &WalkDirScanner) scan(max_depth int, max_results int) []domain.FileEntry {
	mut found := []domain.FileEntry{}
	for root in s.roots {
		if !os.is_dir(root) {
			continue
		}
		s.walk_dir(root, 1, max_depth, max_results, mut found)
		if found.len >= max_results {
			break
		}
	}
	return found
}
