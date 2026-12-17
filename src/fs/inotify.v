module fs

import encoding.binary
import os
import domain

#include <sys/inotify.h>
#include <poll.h>
#include <unistd.h>
#include <errno.h>

struct C.pollfd {
	fd      int
	events  i16
	revents i16
}

fn C.inotify_init1(flags int) int
fn C.inotify_add_watch(fd int, pathname &char, mask u32) int
fn C.inotify_rm_watch(fd int, wd int) int
fn C.poll(fds &C.pollfd, nfds u64, timeout int) int
fn C.read(fd int, buf voidptr, count u64) i64
fn C.close(fd int) int

const in_close_write = u32(0x00000008)
const in_moved_from = u32(0x00000040)
const in_moved_to = u32(0x00000080)
const in_create = u32(0x00000100)
const in_delete = u32(0x00000200)
const in_delete_self = u32(0x00000400)
const in_move_self = u32(0x00000800)
const in_q_overflow = u32(0x00004000)
const in_ignored = u32(0x00008000)
const in_onlydir = u32(0x01000000)
const in_dont_follow = u32(0x02000000)
const in_isdir = u32(0x40000000)
const watch_mask = in_close_write | in_moved_from | in_moved_to | in_create | in_delete | in_delete_self | in_move_self | in_dont_follow | in_onlydir

pub struct InotifyBatch {
pub mut:
	dirty       bool
	full_rescan bool
	paths       []string
}

pub struct LinuxInotifyWatcher {
mut:
	fd                   int
	roots                []string
	excluded_directories map[string]bool
	excluded_extensions  map[string]bool
	include_hidden       bool
	max_depth            int
	wd_to_path           map[int]string
	path_to_wd           map[string]int
	watch_limit_hit      bool
}

pub fn new_inotify_watcher(roots []string, excluded_directories []string, excluded_extensions []string, include_hidden bool, max_depth int) !LinuxInotifyWatcher {
	fd := C.inotify_init1(0x00080800) // IN_NONBLOCK | IN_CLOEXEC
	if fd < 0 {
		return error('inotify_init1 failed')
	}
	mut excl_dirs := map[string]bool{}
	for d in excluded_directories {
		excl_dirs[d] = true
	}
	mut excl_exts := map[string]bool{}
	for e in excluded_extensions {
		excl_exts[e.trim_left('.').to_lower()] = true
	}
	mut w := LinuxInotifyWatcher{
		fd:                   fd
		roots:                roots.map(it.trim_right('/'))
		excluded_directories: excl_dirs
		excluded_extensions:  excl_exts
		include_hidden:       include_hidden
		max_depth:            max_depth
	}
	w.reconcile_watches()
	return w
}

pub fn (mut w LinuxInotifyWatcher) reload_config(roots []string, excluded_directories []string, excluded_extensions []string, include_hidden bool, max_depth int) {
	mut excl_dirs := map[string]bool{}
	for d in excluded_directories {
		excl_dirs[d] = true
	}
	mut excl_exts := map[string]bool{}
	for e in excluded_extensions {
		excl_exts[e.trim_left('.').to_lower()] = true
	}
	w.roots = roots.map(it.trim_right('/'))
	w.excluded_directories = excl_dirs
	w.excluded_extensions = excl_exts
	w.include_hidden = include_hidden
	w.max_depth = max_depth

	// Drop watches that are now ignored or outside configured roots.
	mut to_drop := []string{}
	for p, _ in w.path_to_wd {
		if w.is_under_ignored(p) || !os.is_dir(p) {
			to_drop << p
		}
	}
	for p in to_drop {
		wd := w.path_to_wd[p]
		w.path_to_wd.delete(p)
		w.wd_to_path.delete(wd)
		C.inotify_rm_watch(w.fd, wd)
	}
	w.reconcile_watches()
}

pub fn (mut w LinuxInotifyWatcher) close() {
	if w.fd >= 0 {
		C.close(w.fd)
		w.fd = -1
	}
}

pub fn (mut w LinuxInotifyWatcher) take_watch_limit_hit() bool {
	hit := w.watch_limit_hit
	w.watch_limit_hit = false
	return hit
}

pub fn (mut w LinuxInotifyWatcher) reconcile_watches() {
	for root in w.roots {
		w.add_watch_tree(root, 0)
	}
}

fn (w &LinuxInotifyWatcher) should_skip_name(name string) bool {
	return name.len == 0 || (!w.include_hidden && name.starts_with('.'))
		|| w.excluded_directories[name]
}

fn (w &LinuxInotifyWatcher) is_ext_excluded(name string) bool {
	if w.excluded_extensions.len == 0 {
		return false
	}
	ext := domain.file_ext_lower(name)
	return ext.len > 0 && w.excluded_extensions[ext]
}

fn (w &LinuxInotifyWatcher) is_under_ignored(path string) bool {
	for root in w.roots {
		if path == root {
			return false
		}
		if path.starts_with('${root}/') {
			return path[root.len + 1..].split('/').any(w.should_skip_name(it))
		}
	}
	return true
}

fn (mut w LinuxInotifyWatcher) add_watch_tree(dir string, depth int) {
	if depth > w.max_depth || !os.is_dir(dir) || w.is_under_ignored(dir) {
		return
	}
	if dir !in w.path_to_wd {
		wd := C.inotify_add_watch(w.fd, &char(dir.str), watch_mask)
		if wd >= 0 {
			w.wd_to_path[wd] = dir
			w.path_to_wd[dir] = wd
		} else if C.errno == 28 { // ENOSPC
			w.watch_limit_hit = true
		}
	}
	if depth == w.max_depth {
		return
	}
	local_rules := load_ignore_rules(dir)
	for name in os.ls(dir) or { return } {
		if w.should_skip_name(name) {
			continue
		}
		full := os.join_path(dir, name)
		if local_rules.len > 0 && matches_ignore_rules(local_rules, full, name, true) {
			continue
		}
		if st := os.lstat(full) {
			if st.get_filetype() == .directory {
				w.add_watch_tree(full, depth + 1)
			}
		}
	}
}

fn (mut w LinuxInotifyWatcher) remove_watch_tree(prefix string) {
	mut to_drop := []string{}
	for p, _ in w.path_to_wd {
		if p == prefix || p.starts_with('${prefix}/') {
			to_drop << p
		}
	}
	for p in to_drop {
		wd := w.path_to_wd[p]
		w.path_to_wd.delete(p)
		w.wd_to_path.delete(wd)
		C.inotify_rm_watch(w.fd, wd)
	}
}

pub fn (mut w LinuxInotifyWatcher) poll_events(timeout_ms int) !InotifyBatch {
	mut pfd := C.pollfd{
		fd:     w.fd
		events: i16(0x0001) // POLLIN
	}
	if C.poll(&pfd, 1, timeout_ms) <= 0 || (pfd.revents & 0x0001) == 0 {
		return InotifyBatch{}
	}
	mut batch := InotifyBatch{}
	mut seen := map[string]bool{}
	mut buf := []u8{len: 65536}
	for {
		n := int(C.read(w.fd, buf.data, u64(buf.len)))
		if n <= 0 {
			break
		}
		mut offset := 0
		for offset + 16 <= n {
			wd := int(binary.little_endian_u32(buf[offset..offset + 4]))
			mask := binary.little_endian_u32(buf[offset + 4..offset + 8])
			name_len := int(binary.little_endian_u32(buf[offset + 12..offset + 16]))
			offset += 16
			name_end := if offset + name_len < n { offset + name_len } else { n }
			name_slice := unsafe { buf[offset..name_end] }
			offset = name_end

			if (mask & in_q_overflow) != 0 {
				batch.dirty = true
				batch.full_rescan = true
				continue
			}
			if (mask & in_ignored) != 0 {
				if old_p := w.wd_to_path[wd] {
					w.wd_to_path.delete(wd)
					w.path_to_wd.delete(old_p)
				}
				continue
			}
			base := w.wd_to_path[wd] or { continue }
			mut nul := 0
			for nul < name_slice.len && name_slice[nul] != 0 {
				nul++
			}
			name := if nul > 0 { name_slice[..nul].bytestr() } else { '' }
			is_dir := (mask & in_isdir) != 0
			// Editing `.dsearchignore` changes ignore rules for that subtree -> full rescan.
			if name == '.dsearchignore' {
				batch.dirty = true
				batch.full_rescan = true
				continue
			}
			if name.len > 0 && w.should_skip_name(name) && (mask & in_moved_to) == 0 {
				continue
			}
			if !is_dir && name.len > 0 && w.is_ext_excluded(name) {
				continue
			}
			full_path := if name.len == 0 { base } else { os.join_path(base, name) }
			if (mask & (in_delete | in_delete_self)) != 0 {
				if is_dir {
					w.remove_watch_tree(full_path)
					batch.full_rescan = true
				} else if !seen[full_path] {
					seen[full_path] = true
					batch.paths << full_path
				}
				batch.dirty = true
			} else if (mask & (in_create | in_moved_to)) != 0 && !w.is_under_ignored(full_path) {
				if is_dir {
					w.add_watch_tree(full_path, 0)
					batch.full_rescan = true
				} else if !seen[full_path] {
					seen[full_path] = true
					batch.paths << full_path
				}
				batch.dirty = true
			} else if (mask & (in_close_write | in_moved_from | in_move_self)) != 0
				&& !w.is_under_ignored(full_path) {
				if is_dir || (mask & in_move_self) != 0 {
					batch.full_rescan = true
				} else if !seen[full_path] {
					seen[full_path] = true
					batch.paths << full_path
				}
				batch.dirty = true
			}
		}
	}
	return batch
}
