pub mod image_header;
#[cfg(target_os = "linux")]
pub mod inotify;
#[cfg(not(target_os = "linux"))]
pub mod notify_watcher;
pub mod poll;
pub mod scanner;
pub mod text_extract;
