module fs

import encoding.binary
import os
import time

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
const in_nonblock = int(0x00000800)
const in_cloexec = int(0x00080000)
const pollin = i16(0x0001)
const enospc = 28

const watch_mask = in_close_write | in_moved_from | in_moved_to | in_create | in_delete | in_delete_self | in_move_self | in_dont_follow | in_onlydir

pub enum FsEventKind {
	renamed
	deleted
	modified
	overflow
}

pub struct FsChangeEvent {
pub:
	kind     FsEventKind
	old_path string
	new_path string
	path     string
	is_dir   bool
}

struct PendingCookie {
	created_ms i64
	path       string
	is_dir     bool
}

pub struct LinuxInotifyWatcher {
mut:
	fd                   int
	roots                []string
	excluded_directories map[string]bool
	include_hidden       bool
	max_depth            int
	wd_to_path           map[int]string
	path_to_wd           map[string]int
	pending_cookies      map[u32]PendingCookie
	watch_limit_hit      bool
}

pub fn new_inotify_watcher(roots []string, excluded_directories []string, include_hidden bool, max_depth int) !LinuxInotifyWatcher {
	fd := C.inotify_init1(in_nonblock | in_cloexec)
	if fd < 0 {
		return error('inotify_init1 failed')
	}
	mut excl := map[string]bool{}
	for d in excluded_directories {
		excl[d] = true
	}
	mut w := LinuxInotifyWatcher{
		fd: fd
		roots: roots.clone()
		excluded_directories: excl
		include_hidden: include_hidden
		max_depth: max_depth
	}
	for root in roots {
		w.add_watch_tree(root, 0)
	}
	return w
}

pub fn (mut w LinuxInotifyWatcher) close() {
	if w.fd >= 0 {
		C.close(w.fd)
		w.fd = -1
	}
}

pub fn (w &LinuxInotifyWatcher) has_pending_cookies() bool {
	return w.pending_cookies.len > 0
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

fn (w &LinuxInotifyWatcher) is_under_ignored(path string) bool {
	for root in w.roots {
		if path == root {
			return false
		}
		if path.starts_with('${root}/') {
			rel := path[root.len + 1..]
			for comp in rel.split('/') {
				if w.should_skip_name(comp) {
					return true
				}
			}
			return false
		}
	}
	return true
}

fn (mut w LinuxInotifyWatcher) add_watch_dir(dir string) {
	if dir in w.path_to_wd || w.is_under_ignored(dir) {
		return
	}
	wd := C.inotify_add_watch(w.fd, &char(dir.str), watch_mask)
	if wd >= 0 {
		w.wd_to_path[wd] = dir
		w.path_to_wd[dir] = wd
	} else if C.errno == enospc {
		w.watch_limit_hit = true
	}
}

fn (mut w LinuxInotifyWatcher) add_watch_tree(dir string, depth int) {
	if depth > w.max_depth || !os.is_dir(dir) || w.is_under_ignored(dir) {
		return
	}
	w.add_watch_dir(dir)
	if depth == w.max_depth {
		return
	}
	entries := os.ls(dir) or { return }
	for name in entries {
		if w.should_skip_name(name) {
			continue
		}
		full := os.join_path(dir, name)
		st := os.lstat(full) or { continue }
		if st.get_filetype() == .directory {
			w.add_watch_tree(full, depth + 1)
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

fn (mut w LinuxInotifyWatcher) rekey_watch_tree(old_dir string, new_dir string) {
	mut updates := []string{}
	for p, _ in w.path_to_wd {
		if p == old_dir || p.starts_with('${old_dir}/') {
			updates << p
		}
	}
	for p in updates {
		wd := w.path_to_wd[p]
		updated := if p == old_dir { new_dir } else { '${new_dir}${p[old_dir.len..]}' }
		w.path_to_wd.delete(p)
		w.path_to_wd[updated] = wd
		w.wd_to_path[wd] = updated
	}
}

pub fn (mut w LinuxInotifyWatcher) poll_events(timeout_ms int) ![]FsChangeEvent {
	mut pfd := C.pollfd{
		fd: w.fd
		events: pollin
		revents: 0
	}
	rc := C.poll(&pfd, 1, timeout_ms)
	mut out := []FsChangeEvent{}
	if rc > 0 && (pfd.revents & pollin) != 0 {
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
				cookie := binary.little_endian_u32(buf[offset + 8..offset + 12])
				name_len := int(binary.little_endian_u32(buf[offset + 12..offset + 16]))
				offset += 16
				name_end := if offset + name_len < n { offset + name_len } else { n }
				name_slice := unsafe { buf[offset..name_end] }
				offset = name_end

				if (mask & in_q_overflow) != 0 {
					out << FsChangeEvent{
						kind: .overflow
					}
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
				mut name := ''
				if name_slice.len > 0 && name_slice[0] != 0 {
					mut nul := 0
					for nul < name_slice.len && name_slice[nul] != 0 {
						nul++
					}
					name = name_slice[..nul].bytestr()
				}
				is_dir := (mask & in_isdir) != 0
				if name.len > 0 && w.should_skip_name(name) && (mask & in_moved_to) == 0 {
					continue
				}
				full_path := if name.len == 0 { base } else { os.join_path(base, name) }
				now_ms := time.now().unix_milli()

				if (mask & in_moved_from) != 0 {
					w.pending_cookies[cookie] = PendingCookie{
						created_ms: now_ms
						path: full_path
						is_dir: is_dir
					}
				} else if (mask & in_moved_to) != 0 {
					if pc := w.pending_cookies[cookie] {
						w.pending_cookies.delete(cookie)
						if w.is_under_ignored(full_path) {
							out << FsChangeEvent{
								kind: .deleted
								path: pc.path
								is_dir: pc.is_dir
							}
							if pc.is_dir {
								w.remove_watch_tree(pc.path)
							}
						} else {
							if pc.is_dir {
								w.rekey_watch_tree(pc.path, full_path)
							}
							out << FsChangeEvent{
								kind: .renamed
								old_path: pc.path
								new_path: full_path
								is_dir: pc.is_dir
							}
						}
					} else if !w.is_under_ignored(full_path) {
						if is_dir {
							w.add_watch_tree(full_path, 0)
						}
						out << FsChangeEvent{
							kind: .modified
						}
					}
				} else if (mask & (in_delete | in_delete_self)) != 0 {
					if is_dir {
						w.remove_watch_tree(full_path)
					}
					out << FsChangeEvent{
						kind: .deleted
						path: full_path
						is_dir: is_dir
					}
				} else if (mask & in_create) != 0 {
					if !w.is_under_ignored(full_path) {
						if is_dir {
							w.add_watch_tree(full_path, 0)
						}
						out << FsChangeEvent{
							kind: .modified
						}
					}
				} else if (mask & in_close_write) != 0 && !is_dir
					&& !w.is_under_ignored(full_path) {
					out << FsChangeEvent{
						kind: .modified
					}
				}
			}
		}
	}

	now_ms := time.now().unix_milli()
	mut expired := []u32{}
	for c, pc in w.pending_cookies {
		if now_ms - pc.created_ms >= 250 {
			expired << c
		}
	}
	for c in expired {
		pc := w.pending_cookies[c]
		w.pending_cookies.delete(c)
		if pc.is_dir {
			w.remove_watch_tree(pc.path)
		}
		out << FsChangeEvent{
			kind: .deleted
			path: pc.path
			is_dir: pc.is_dir
		}
	}
	return out
}
