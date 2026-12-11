//! Native recursive watcher for platforms other than Linux.
//!
//! Linux keeps its purpose-built inotify adapter; everywhere else this module
//! wraps the cross-platform `notify` crate (ReadDirectoryChangesW on Windows,
//! FSEvents/kqueue on macOS). Renames arrive as separate `From`/`To` events on
//! Windows, so they are paired here and re-emitted as a single `Renamed`.

use crate::error::{DsearchError, Result};
use crate::ports::watcher::{FsChangeEvent, FsWatcher};
use notify::event::{ModifyKind, RemoveKind, RenameMode};
use notify::{Event, EventKind, RecursiveMode, Watcher};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError};
use std::time::{Duration, Instant};

/// How long an unpaired rename source is kept before it is reported as a
/// deletion. Mirrors the inotify watcher's cookie lifetime.
const RENAME_PAIR_TTL: Duration = Duration::from_millis(250);

pub struct NotifyWatcher {
    watcher: notify::RecommendedWatcher,
    rx: Receiver<notify::Result<Event>>,
    roots: Vec<PathBuf>,
    excluded_directories: HashSet<String>,
    include_hidden: bool,
    watched_roots: HashSet<PathBuf>,
    pending_from: HashMap<PathBuf, Instant>,
    watch_limit_hit: bool,
}

impl NotifyWatcher {
    pub fn new(
        roots: Vec<PathBuf>,
        excluded_directories: Vec<String>,
        include_hidden: bool,
        _max_depth: usize,
    ) -> Result<Self> {
        let (tx, rx) = channel();
        let watcher = notify::recommended_watcher(move |res| {
            let _ = tx.send(res);
        })
        .map_err(|error| {
            DsearchError::ExternalTool(format!("cannot create filesystem watcher: {error}"))
        })?;

        let mut watcher = Self {
            watcher,
            rx,
            roots,
            excluded_directories: excluded_directories.into_iter().collect(),
            include_hidden,
            watched_roots: HashSet::new(),
            pending_from: HashMap::new(),
            watch_limit_hit: false,
        };
        watcher.reconcile_watches();
        Ok(watcher)
    }

    fn is_under_ignored(&self, path: &Path) -> bool {
        path_is_ignored(
            &self.roots,
            &self.excluded_directories,
            self.include_hidden,
            path,
        )
    }

    pub fn has_pending_cookies(&self) -> bool {
        self.pending_from
            .values()
            .any(|seen| seen.elapsed() < RENAME_PAIR_TTL)
    }

    pub fn take_watch_limit_hit(&mut self) -> bool {
        std::mem::replace(&mut self.watch_limit_hit, false)
    }

    /// Re-add watches for roots that appeared after daemon startup and drop
    /// watches for roots that disappeared. `notify` handles new subdirectories
    /// inside an existing recursive watch on its own.
    pub fn reconcile_watches(&mut self) {
        let roots = self.roots.clone();
        let mut still_watched = HashSet::new();
        for root in roots {
            if !root.is_dir() {
                continue;
            }
            if self.watched_roots.contains(&root) {
                still_watched.insert(root);
                continue;
            }
            match self.watcher.watch(&root, RecursiveMode::Recursive) {
                Ok(()) => {
                    still_watched.insert(root);
                }
                Err(error) => self.note_error(&error),
            }
        }
        for gone in self.watched_roots.difference(&still_watched) {
            let _ = self.watcher.unwatch(gone);
        }
        self.watched_roots = still_watched;
    }

    fn note_error(&mut self, error: &notify::Error) {
        if matches!(error.kind, notify::ErrorKind::MaxFilesWatch) {
            self.watch_limit_hit = true;
        }
    }

    pub fn poll_events(&mut self, timeout_ms: i32) -> Result<Vec<FsChangeEvent>> {
        let mut out = Vec::new();
        let timeout = Duration::from_millis(timeout_ms.max(0) as u64);

        match self.rx.recv_timeout(timeout) {
            Ok(Ok(event)) => self.handle_event(event, &mut out),
            Ok(Err(error)) => self.handle_error(error, &mut out),
            Err(RecvTimeoutError::Timeout) | Err(RecvTimeoutError::Disconnected) => {}
        }

        // Drain whatever else is already queued without waiting again.
        loop {
            match self.rx.try_recv() {
                Ok(Ok(event)) => self.handle_event(event, &mut out),
                Ok(Err(error)) => self.handle_error(error, &mut out),
                Err(_) => break,
            }
        }

        self.expire_pending(&mut out);
        Ok(out)
    }

    fn handle_error(&mut self, error: notify::Error, out: &mut Vec<FsChangeEvent>) {
        if matches!(error.kind, notify::ErrorKind::MaxFilesWatch) {
            self.watch_limit_hit = true;
            return;
        }
        // The backend lost events (buffer overflow, watch removed, ...). A full
        // reconcile sync is the safe recovery path.
        out.push(FsChangeEvent::Overflow);
    }

    fn handle_event(&mut self, event: Event, out: &mut Vec<FsChangeEvent>) {
        if event.need_rescan() {
            out.push(FsChangeEvent::Overflow);
            return;
        }

        match event.kind {
            EventKind::Access(_) => {}
            EventKind::Create(_) => {
                for path in event.paths {
                    if !self.is_under_ignored(&path) {
                        out.push(FsChangeEvent::Modified);
                    }
                }
            }
            EventKind::Modify(ModifyKind::Name(mode)) => {
                self.handle_rename(mode, event.paths, out);
            }
            EventKind::Modify(_) => {
                for path in &event.paths {
                    if !self.is_under_ignored(path) {
                        out.push(FsChangeEvent::Modified);
                    }
                }
            }
            EventKind::Remove(kind) => {
                let kind_is_dir = match kind {
                    RemoveKind::File => Some(false),
                    RemoveKind::Folder => Some(true),
                    // ReadDirectoryChangesW reports plain files and folders as
                    // `Any`. Treating an ambiguous removal as a directory also
                    // deletes the prefixed rows when it really was a folder and
                    // is harmless when it was a file.
                    _ => None,
                };
                for path in event.paths {
                    if self.is_under_ignored(&path) {
                        continue;
                    }
                    let is_dir = kind_is_dir.unwrap_or(true);
                    out.push(FsChangeEvent::Deleted { path, is_dir });
                }
            }
            EventKind::Any | EventKind::Other => {
                for path in &event.paths {
                    if !self.is_under_ignored(path) {
                        out.push(FsChangeEvent::Modified);
                    }
                }
            }
        }
    }

    fn handle_rename(
        &mut self,
        mode: RenameMode,
        paths: Vec<PathBuf>,
        out: &mut Vec<FsChangeEvent>,
    ) {
        match mode {
            RenameMode::Both => {
                if paths.len() >= 2 {
                    self.pair_rename(paths[0].clone(), paths[1].clone(), out);
                } else {
                    self.handle_ambiguous_rename(paths, out);
                }
            }
            RenameMode::From => {
                if let Some(old_path) = paths.into_iter().next() {
                    // Wait for the matching `To`; if it never arrives the entry
                    // expires as a deletion.
                    if !self.is_under_ignored(&old_path) {
                        self.pending_from.insert(old_path, Instant::now());
                    }
                }
            }
            RenameMode::To => {
                if let Some(new_path) = paths.into_iter().next() {
                    if let Some((old_path, _)) = self.take_newest_pending() {
                        self.pair_rename(old_path, new_path, out);
                    } else if !self.is_under_ignored(&new_path) {
                        // Moved into the indexed tree from outside it.
                        out.push(FsChangeEvent::Modified);
                    }
                }
            }
            RenameMode::Any if paths.len() >= 2 => {
                self.pair_rename(paths[0].clone(), paths[1].clone(), out);
            }
            RenameMode::Any | RenameMode::Other => {
                self.handle_ambiguous_rename(paths, out);
            }
        }
    }

    fn handle_ambiguous_rename(&mut self, paths: Vec<PathBuf>, out: &mut Vec<FsChangeEvent>) {
        for path in paths {
            if !self.is_under_ignored(&path) {
                out.push(FsChangeEvent::Modified);
            }
        }
    }

    fn pair_rename(&mut self, old_path: PathBuf, new_path: PathBuf, out: &mut Vec<FsChangeEvent>) {
        let old_ignored = self.is_under_ignored(&old_path);
        let new_ignored = self.is_under_ignored(&new_path);
        match (old_ignored, new_ignored) {
            (false, false) => {
                let is_dir = new_path.is_dir();
                out.push(FsChangeEvent::Renamed {
                    old_path,
                    new_path,
                    is_dir,
                });
            }
            (false, true) => out.push(FsChangeEvent::Deleted {
                path: old_path,
                is_dir: true,
            }),
            (true, false) => out.push(FsChangeEvent::Modified),
            (true, true) => {}
        }
    }

    fn take_newest_pending(&mut self) -> Option<(PathBuf, Instant)> {
        let newest = self
            .pending_from
            .iter()
            .max_by_key(|(_, seen)| **seen)
            .map(|(path, seen)| (path.clone(), *seen))?;
        self.pending_from.remove(&newest.0);
        Some(newest)
    }

    fn expire_pending(&mut self, out: &mut Vec<FsChangeEvent>) {
        let expired: Vec<PathBuf> = self
            .pending_from
            .iter()
            .filter(|(_, seen)| seen.elapsed() >= RENAME_PAIR_TTL)
            .map(|(path, _)| path.clone())
            .collect();
        for path in expired {
            self.pending_from.remove(&path);
            out.push(FsChangeEvent::Deleted { path, is_dir: true });
        }
    }
}

fn is_skipped_name(
    name: &str,
    excluded_directories: &HashSet<String>,
    include_hidden: bool,
) -> bool {
    name.is_empty()
        || (!include_hidden && name.starts_with('.'))
        || excluded_directories.contains(name)
}

fn path_is_ignored(
    roots: &[PathBuf],
    excluded_directories: &HashSet<String>,
    include_hidden: bool,
    path: &Path,
) -> bool {
    for root in roots {
        if let Ok(relative) = path.strip_prefix(root) {
            return relative
                .components()
                .any(|component| match component.as_os_str().to_str() {
                    Some(name) => is_skipped_name(name, excluded_directories, include_hidden),
                    None => true,
                });
        }
    }
    true
}

impl FsWatcher for NotifyWatcher {
    fn poll_events(&mut self, timeout_ms: i32) -> Result<Vec<FsChangeEvent>> {
        NotifyWatcher::poll_events(self, timeout_ms)
    }

    fn has_pending_cookies(&self) -> bool {
        NotifyWatcher::has_pending_cookies(self)
    }

    fn take_watch_limit_hit(&mut self) -> bool {
        NotifyWatcher::take_watch_limit_hit(self)
    }

    fn reconcile_watches(&mut self) {
        NotifyWatcher::reconcile_watches(self)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn excluded(names: &[&str]) -> HashSet<String> {
        names.iter().map(|name| (*name).to_string()).collect()
    }

    #[test]
    fn hidden_and_excluded_components_are_ignored() {
        let roots = vec![PathBuf::from("/data")];
        let excluded = excluded(&["target", "node_modules"]);

        assert!(!path_is_ignored(
            &roots,
            &excluded,
            false,
            Path::new("/data/notes/a.md")
        ));
        assert!(path_is_ignored(
            &roots,
            &excluded,
            false,
            Path::new("/data/.git/config")
        ));
        assert!(path_is_ignored(
            &roots,
            &excluded,
            false,
            Path::new("/data/project/target/debug/app")
        ));
        assert!(!path_is_ignored(
            &roots,
            &excluded,
            true,
            Path::new("/data/.git/config")
        ));
        assert!(path_is_ignored(
            &roots,
            &excluded,
            true,
            Path::new("/elsewhere/a.md")
        ));
    }
}
