use crate::error::Result;
use std::path::PathBuf;

#[derive(Debug, Clone)]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub enum FsChangeEvent {
    Renamed {
        old_path: PathBuf,
        new_path: PathBuf,
        is_dir: bool,
    },
    Deleted {
        path: PathBuf,
        is_dir: bool,
    },
    Modified,
    Overflow,
}

pub trait FsWatcher {
    fn poll_events(&mut self, timeout_ms: i32) -> Result<Vec<FsChangeEvent>>;
    fn has_pending_cookies(&self) -> bool;
    fn take_watch_limit_hit(&mut self) -> bool;
    fn reconcile_watches(&mut self);
}
