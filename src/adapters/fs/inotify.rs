use crate::error::{DsearchError, Result};
use crate::ports::watcher::{FsChangeEvent, FsWatcher};
use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use walkdir::WalkDir;

const WATCH_MASK: u32 = libc::IN_CLOSE_WRITE
    | libc::IN_MOVED_FROM
    | libc::IN_MOVED_TO
    | libc::IN_CREATE
    | libc::IN_DELETE
    | libc::IN_DELETE_SELF
    | libc::IN_MOVE_SELF
    | libc::IN_DONT_FOLLOW
    | libc::IN_ONLYDIR;

const COOKIE_TTL: Duration = Duration::from_millis(250);

pub struct LinuxInotifyWatcher {
    fd: i32,
    roots: Vec<PathBuf>,
    excluded_directories: HashSet<String>,
    include_hidden: bool,
    max_depth: usize,
    wd_to_path: HashMap<i32, PathBuf>,
    path_to_wd: HashMap<PathBuf, i32>,
    pending_cookies: HashMap<u32, (Instant, PathBuf, bool)>,
    watch_limit_hit: bool,
}

impl LinuxInotifyWatcher {
    pub fn new(
        roots: Vec<PathBuf>,
        excluded_directories: Vec<String>,
        include_hidden: bool,
        max_depth: usize,
    ) -> Result<Self> {
        let fd = unsafe { libc::inotify_init1(libc::IN_NONBLOCK | libc::IN_CLOEXEC) };
        if fd < 0 {
            return Err(DsearchError::Io(std::io::Error::last_os_error()));
        }

        let mut watcher = Self {
            fd,
            roots: roots.clone(),
            excluded_directories: excluded_directories.into_iter().collect(),
            include_hidden,
            max_depth,
            wd_to_path: HashMap::new(),
            path_to_wd: HashMap::new(),
            pending_cookies: HashMap::new(),
            watch_limit_hit: false,
        };

        for root in &roots {
            watcher.add_watch_tree(root);
        }
        Ok(watcher)
    }

    pub fn has_pending_cookies(&self) -> bool {
        !self.pending_cookies.is_empty()
    }

    pub fn take_watch_limit_hit(&mut self) -> bool {
        std::mem::replace(&mut self.watch_limit_hit, false)
    }

    /// Re-add watches for roots and directories that appeared after daemon startup.
    /// Existing watches are left untouched.
    pub fn reconcile_watches(&mut self) {
        let roots = self.roots.clone();
        for root in roots {
            self.add_watch_tree(&root);
        }
    }

    fn should_skip_name(&self, name: &str) -> bool {
        name.is_empty()
            || (!self.include_hidden && name.starts_with('.'))
            || self.excluded_directories.contains(name)
    }

    fn is_under_ignored(&self, path: &Path) -> bool {
        for root in &self.roots {
            if let Ok(rel) = path.strip_prefix(root) {
                return rel.components().any(|c| {
                    c.as_os_str()
                        .to_str()
                        .map(|name| self.should_skip_name(name))
                        .unwrap_or(true)
                });
            }
        }
        true
    }

    fn add_watch_dir(&mut self, dir: &Path) {
        if self.path_to_wd.contains_key(dir) || self.is_under_ignored(dir) {
            return;
        }
        let Ok(c_path) = CString::new(dir.as_os_str().as_bytes()) else {
            return;
        };
        let wd = unsafe { libc::inotify_add_watch(self.fd, c_path.as_ptr(), WATCH_MASK) };
        if wd >= 0 {
            self.wd_to_path.insert(wd, dir.to_path_buf());
            self.path_to_wd.insert(dir.to_path_buf(), wd);
        } else if std::io::Error::last_os_error().raw_os_error() == Some(libc::ENOSPC) {
            self.watch_limit_hit = true;
        }
    }

    fn add_watch_tree(&mut self, root: &Path) {
        if !root.is_dir() || self.is_under_ignored(root) {
            return;
        }
        let excluded_directories = self.excluded_directories.clone();
        let include_hidden = self.include_hidden;
        let max_depth = self.max_depth;
        let directories: Vec<PathBuf> = WalkDir::new(root)
            .max_depth(max_depth)
            .follow_links(false)
            .into_iter()
            .filter_entry(move |entry| {
                if entry.depth() == 0 {
                    return true;
                }
                let name = entry.file_name().to_str().unwrap_or("");
                entry.file_type().is_dir()
                    && !name.is_empty()
                    && (include_hidden || !name.starts_with('.'))
                    && !excluded_directories.contains(name)
            })
            .flatten()
            .map(|entry| entry.into_path())
            .collect();

        for directory in directories {
            self.add_watch_dir(&directory);
        }
    }

    fn remove_watch_tree(&mut self, prefix: &Path) {
        let to_drop: Vec<(PathBuf, i32)> = self
            .path_to_wd
            .iter()
            .filter(|(p, _)| *p == prefix || p.starts_with(prefix))
            .map(|(p, &wd)| (p.clone(), wd))
            .collect();

        for (p, wd) in to_drop {
            self.path_to_wd.remove(&p);
            self.wd_to_path.remove(&wd);
            unsafe {
                libc::inotify_rm_watch(self.fd, wd);
            }
        }
    }

    fn rekey_watch_tree(&mut self, old_dir: &Path, new_dir: &Path) {
        let updates: Vec<(PathBuf, i32)> = self
            .path_to_wd
            .iter()
            .filter(|(p, _)| *p == old_dir || p.starts_with(old_dir))
            .map(|(p, &wd)| (p.clone(), wd))
            .collect();

        for (p, wd) in updates {
            if let Ok(rel) = p.strip_prefix(old_dir) {
                let updated = if rel.as_os_str().is_empty() {
                    new_dir.to_path_buf()
                } else {
                    new_dir.join(rel)
                };
                self.path_to_wd.remove(&p);
                self.path_to_wd.insert(updated.clone(), wd);
                self.wd_to_path.insert(wd, updated);
            }
        }
    }

    pub fn poll_events(&mut self, timeout_ms: i32) -> Result<Vec<FsChangeEvent>> {
        let mut pfd = libc::pollfd {
            fd: self.fd,
            events: libc::POLLIN,
            revents: 0,
        };
        let poll_rc = unsafe { libc::poll(&mut pfd, 1, timeout_ms) };
        if poll_rc < 0 {
            let err = std::io::Error::last_os_error();
            if err.kind() != std::io::ErrorKind::Interrupted {
                return Err(DsearchError::Io(err));
            }
        }

        let mut out = Vec::new();
        let mut buf = [0u8; 65536];

        if poll_rc > 0 && (pfd.revents & libc::POLLIN) != 0 {
            loop {
                let n = unsafe {
                    libc::read(self.fd, buf.as_mut_ptr() as *mut libc::c_void, buf.len())
                };
                if n <= 0 {
                    break;
                }
                let bytes = &buf[..n as usize];
                let mut offset = 0usize;

                while offset + 16 <= bytes.len() {
                    let wd = i32::from_ne_bytes(bytes[offset..offset + 4].try_into().unwrap());
                    let mask =
                        u32::from_ne_bytes(bytes[offset + 4..offset + 8].try_into().unwrap());
                    let cookie =
                        u32::from_ne_bytes(bytes[offset + 8..offset + 12].try_into().unwrap());
                    let name_len =
                        u32::from_ne_bytes(bytes[offset + 12..offset + 16].try_into().unwrap())
                            as usize;
                    offset += 16;

                    let name_end = (offset + name_len).min(bytes.len());
                    let name_slice = &bytes[offset..name_end];
                    offset = name_end;

                    if (mask & libc::IN_Q_OVERFLOW) != 0 {
                        out.push(FsChangeEvent::Overflow);
                        continue;
                    }

                    if (mask & libc::IN_IGNORED) != 0 {
                        if let Some(old_p) = self.wd_to_path.remove(&wd) {
                            self.path_to_wd.remove(&old_p);
                        }
                        continue;
                    }

                    let Some(base) = self.wd_to_path.get(&wd).cloned() else {
                        continue;
                    };

                    let name = if name_slice.is_empty() || name_slice[0] == 0 {
                        String::new()
                    } else {
                        CStr::from_bytes_until_nul(name_slice)
                            .map(|c| c.to_string_lossy().into_owned())
                            .unwrap_or_default()
                    };

                    let is_dir = (mask & libc::IN_ISDIR) != 0;
                    if !name.is_empty()
                        && self.should_skip_name(&name)
                        && (mask & libc::IN_MOVED_TO) == 0
                    {
                        continue;
                    }

                    let full_path = if name.is_empty() {
                        base
                    } else {
                        base.join(&name)
                    };

                    if (mask & libc::IN_MOVED_FROM) != 0 {
                        self.pending_cookies
                            .insert(cookie, (Instant::now(), full_path, is_dir));
                    } else if (mask & libc::IN_MOVED_TO) != 0 {
                        if let Some((_, old_path, was_dir)) = self.pending_cookies.remove(&cookie) {
                            if self.is_under_ignored(&full_path) {
                                out.push(FsChangeEvent::Deleted {
                                    path: old_path.clone(),
                                    is_dir: was_dir,
                                });
                                if was_dir {
                                    self.remove_watch_tree(&old_path);
                                }
                            } else {
                                if was_dir {
                                    self.rekey_watch_tree(&old_path, &full_path);
                                }
                                out.push(FsChangeEvent::Renamed {
                                    old_path,
                                    new_path: full_path,
                                    is_dir: was_dir,
                                });
                            }
                        } else if !self.is_under_ignored(&full_path) {
                            if is_dir {
                                self.add_watch_tree(&full_path);
                            }
                            out.push(FsChangeEvent::Modified);
                        }
                    } else if (mask & (libc::IN_DELETE | libc::IN_DELETE_SELF)) != 0 {
                        if is_dir {
                            self.remove_watch_tree(&full_path);
                        }
                        out.push(FsChangeEvent::Deleted {
                            path: full_path,
                            is_dir,
                        });
                    } else if (mask & libc::IN_CREATE) != 0 {
                        if !self.is_under_ignored(&full_path) {
                            if is_dir {
                                self.add_watch_tree(&full_path);
                            }
                            // IN_CREATE is important for empty files and applications that
                            // keep a newly-created file open without immediately writing it.
                            // IN_CLOSE_WRITE will trigger a second sync after content arrives.
                            out.push(FsChangeEvent::Modified);
                        }
                    } else if (mask & libc::IN_CLOSE_WRITE) != 0
                        && !is_dir
                        && !self.is_under_ignored(&full_path)
                    {
                        out.push(FsChangeEvent::Modified);
                    }
                }
            }
        }

        // Expire unpaired IN_MOVED_FROM cookies (e.g., file moved outside watched roots)
        let expired: Vec<u32> = self
            .pending_cookies
            .iter()
            .filter(|(_, (ts, _, _))| ts.elapsed() >= COOKIE_TTL)
            .map(|(&c, _)| c)
            .collect();

        for c in expired {
            if let Some((_, old_path, is_dir)) = self.pending_cookies.remove(&c) {
                if is_dir {
                    self.remove_watch_tree(&old_path);
                }
                out.push(FsChangeEvent::Deleted {
                    path: old_path,
                    is_dir,
                });
            }
        }

        Ok(out)
    }
}

impl FsWatcher for LinuxInotifyWatcher {
    fn poll_events(&mut self, timeout_ms: i32) -> Result<Vec<FsChangeEvent>> {
        LinuxInotifyWatcher::poll_events(self, timeout_ms)
    }

    fn has_pending_cookies(&self) -> bool {
        LinuxInotifyWatcher::has_pending_cookies(self)
    }

    fn take_watch_limit_hit(&mut self) -> bool {
        LinuxInotifyWatcher::take_watch_limit_hit(self)
    }

    fn reconcile_watches(&mut self) {
        LinuxInotifyWatcher::reconcile_watches(self)
    }
}

impl Drop for LinuxInotifyWatcher {
    fn drop(&mut self) {
        if self.fd >= 0 {
            unsafe {
                libc::close(self.fd);
            }
        }
    }
}
