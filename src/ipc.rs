//! Tiny local status channel between the background indexer and desktop
//! frontends.
//!
//! On Windows this is a named pipe; on Unix it is a socket in the state
//! directory. The daemon serves a JSON snapshot and clients (CLI `status`,
//! Tauri) read it before falling back to `daemon-state.json`.
//!
//! The channel is rendezvous-only: a missing server is reported as `None`
//! immediately instead of blocking the caller.

use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};
use std::time::Duration;

pub type Snapshot = Arc<Mutex<serde_json::Value>>;

pub fn new_snapshot() -> Snapshot {
    Arc::new(Mutex::new(serde_json::Value::Null))
}

/// Serve status snapshots until `shutdown` is set. Call from a dedicated thread.
pub fn serve_status(state_dir: PathBuf, snapshot: Snapshot, shutdown: Arc<AtomicBool>) {
    imp::serve(&state_dir, &snapshot, &shutdown);
}

/// Query the daemon status channel, giving up after `timeout`.
pub fn query_status(state_dir: &Path, timeout: Duration) -> Option<serde_json::Value> {
    imp::query(state_dir, timeout)
}

/// Best-effort connection used to wake a server blocked waiting for a client so
/// it can observe `shutdown`.
pub fn wake(state_dir: &Path) {
    let _ = imp::query(state_dir, Duration::from_millis(20));
}

/// Stable per-state-directory channel identifier, so multiple configs do not
/// collide.
fn channel_id(state_dir: &Path) -> String {
    let normalized = state_dir
        .canonicalize()
        .unwrap_or_else(|_| state_dir.to_path_buf());
    let hash = blake3::hash(normalized.to_string_lossy().as_bytes());
    hash.to_hex()[..16].to_string()
}

#[cfg(windows)]
mod imp {
    use super::*;
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::sync::atomic::Ordering;
    use windows_sys::Win32::Foundation::{
        CloseHandle, GetLastError, ERROR_PIPE_BUSY, ERROR_PIPE_CONNECTED, GENERIC_READ,
        GENERIC_WRITE, INVALID_HANDLE_VALUE,
    };
    use windows_sys::Win32::Storage::FileSystem::{
        CreateFileW, FlushFileBuffers, ReadFile, WriteFile, OPEN_EXISTING, PIPE_ACCESS_DUPLEX,
    };
    use windows_sys::Win32::System::Pipes::{
        ConnectNamedPipe, CreateNamedPipeW, DisconnectNamedPipe, WaitNamedPipeW,
        PIPE_UNLIMITED_INSTANCES,
    };

    const BUFFER_SIZE: u32 = 64 * 1024;
    const MAX_RESPONSE: usize = 1024 * 1024;

    fn wide(value: &str) -> Vec<u16> {
        OsStr::new(value)
            .encode_wide()
            .chain(std::iter::once(0))
            .collect()
    }

    fn pipe_name(state_dir: &Path) -> String {
        format!(r"\\.\pipe\dsearch-status-{}", channel_id(state_dir))
    }

    fn write_all(handle: windows_sys::Win32::Foundation::HANDLE, bytes: &[u8]) {
        let mut written_total = 0usize;
        while written_total < bytes.len() {
            let mut written: u32 = 0;
            let chunk = &bytes[written_total..];
            let ok = unsafe {
                WriteFile(
                    handle,
                    chunk.as_ptr(),
                    chunk.len() as u32,
                    &mut written,
                    std::ptr::null_mut(),
                )
            };
            if ok == 0 || written == 0 {
                return;
            }
            written_total += written as usize;
        }
    }

    pub fn serve(state_dir: &Path, snapshot: &Snapshot, shutdown: &AtomicBool) {
        let name = wide(&pipe_name(state_dir));
        while !shutdown.load(Ordering::SeqCst) {
            let handle = unsafe {
                CreateNamedPipeW(
                    name.as_ptr(),
                    PIPE_ACCESS_DUPLEX,
                    0, // byte type, byte read mode, blocking
                    PIPE_UNLIMITED_INSTANCES,
                    BUFFER_SIZE,
                    4096,
                    0,
                    std::ptr::null(),
                )
            };
            if handle == INVALID_HANDLE_VALUE {
                std::thread::sleep(Duration::from_millis(100));
                continue;
            }

            let connected = unsafe { ConnectNamedPipe(handle, std::ptr::null_mut()) } != 0
                || unsafe { GetLastError() } == ERROR_PIPE_CONNECTED;
            if connected {
                // The server speaks first: a client only connects and reads, so
                // there is no request to drain.
                if let Ok(payload) = snapshot.lock().map(|value| value.to_string()) {
                    write_all(handle, payload.as_bytes());
                    // Wait until the client has consumed the payload before
                    // disconnecting, otherwise unread data would be discarded.
                    unsafe {
                        FlushFileBuffers(handle);
                    }
                }
                unsafe {
                    DisconnectNamedPipe(handle);
                }
            }
            unsafe {
                CloseHandle(handle);
            }
        }
    }

    pub fn query(state_dir: &Path, timeout: Duration) -> Option<serde_json::Value> {
        let name = wide(&pipe_name(state_dir));
        let deadline = std::time::Instant::now() + timeout;
        loop {
            let handle = unsafe {
                CreateFileW(
                    name.as_ptr(),
                    GENERIC_READ | GENERIC_WRITE,
                    0,
                    std::ptr::null(),
                    OPEN_EXISTING,
                    0,
                    std::ptr::null_mut(),
                )
            };
            if handle != INVALID_HANDLE_VALUE {
                return read_response(handle);
            }
            if unsafe { GetLastError() } != ERROR_PIPE_BUSY {
                return None;
            }
            if std::time::Instant::now() >= deadline {
                return None;
            }
            let remaining = deadline
                .saturating_duration_since(std::time::Instant::now())
                .as_millis() as u32;
            let _ = unsafe { WaitNamedPipeW(name.as_ptr(), remaining.max(1)) };
        }
    }

    fn read_response(handle: windows_sys::Win32::Foundation::HANDLE) -> Option<serde_json::Value> {
        let mut response = Vec::new();
        let mut buffer = vec![0u8; BUFFER_SIZE as usize];
        loop {
            let mut read: u32 = 0;
            let ok = unsafe {
                ReadFile(
                    handle,
                    buffer.as_mut_ptr(),
                    buffer.len() as u32,
                    &mut read,
                    std::ptr::null_mut(),
                )
            };
            if ok == 0 || read == 0 {
                break;
            }
            response.extend_from_slice(&buffer[..read as usize]);
            if response.len() > MAX_RESPONSE {
                break;
            }
        }
        unsafe {
            CloseHandle(handle);
        }
        serde_json::from_slice(&response).ok()
    }
}

#[cfg(unix)]
mod imp {
    use super::*;
    use std::io::{Read, Write};
    use std::os::unix::net::{UnixListener, UnixStream};
    use std::sync::atomic::Ordering;

    fn socket_path(state_dir: &Path) -> PathBuf {
        let candidate = state_dir.join("status.sock");
        // Unix socket paths are limited to ~104 bytes; fall back to the temp dir.
        if candidate.as_os_str().len() < 100 {
            candidate
        } else {
            std::env::temp_dir().join(format!("dsearch-status-{}.sock", channel_id(state_dir)))
        }
    }

    pub fn serve(state_dir: &Path, snapshot: &Snapshot, shutdown: &AtomicBool) {
        let path = socket_path(state_dir);
        let _ = std::fs::remove_file(&path);
        let Ok(listener) = UnixListener::bind(&path) else {
            return;
        };
        let _ = listener.set_nonblocking(true);
        while !shutdown.load(Ordering::SeqCst) {
            match listener.accept() {
                Ok((mut stream, _)) => {
                    let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
                    if let Ok(payload) = snapshot.lock().map(|value| value.to_string()) {
                        let _ = stream.write_all(payload.as_bytes());
                        let _ = stream.flush();
                    }
                }
                Err(ref error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(25));
                }
                Err(_) => std::thread::sleep(Duration::from_millis(25)),
            }
        }
        let _ = std::fs::remove_file(&path);
    }

    pub fn query(state_dir: &Path, timeout: Duration) -> Option<serde_json::Value> {
        let path = socket_path(state_dir);
        let mut stream = UnixStream::connect(&path).ok()?;
        let _ = stream.set_read_timeout(Some(timeout.max(Duration::from_millis(1))));
        let mut response = Vec::new();
        stream.read_to_end(&mut response).ok()?;
        serde_json::from_slice(&response).ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};

    #[test]
    fn status_round_trips_over_the_local_channel() {
        let state_dir = std::env::temp_dir().join(format!(
            "dsearch-ipc-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&state_dir).unwrap();

        let snapshot = new_snapshot();
        *snapshot.lock().unwrap() = serde_json::json!({
            "state": { "pid": 4242, "paused": false },
            "guard": { "on_battery": false },
        });
        let shutdown = Arc::new(AtomicBool::new(false));
        let server = {
            let state_dir = state_dir.clone();
            let snapshot = Arc::clone(&snapshot);
            let shutdown = Arc::clone(&shutdown);
            std::thread::spawn(move || serve_status(state_dir, snapshot, shutdown))
        };

        let mut response = None;
        for _ in 0..100 {
            if let Some(value) = query_status(&state_dir, Duration::from_millis(50)) {
                response = Some(value);
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        let response = response.expect("status server did not answer");
        assert_eq!(response["state"]["pid"], 4242);
        assert_eq!(response["guard"]["on_battery"], false);

        shutdown.store(true, Ordering::SeqCst);
        // The server may be blocked in ConnectNamedPipe; poke it so it can
        // observe the shutdown flag. We intentionally do not join a possibly
        // still-blocked accept: the daemon lets the thread die with the process
        // and the test runner does the same.
        for _ in 0..20 {
            if server.is_finished() {
                break;
            }
            wake(&state_dir);
            std::thread::sleep(Duration::from_millis(10));
        }
        let _ = std::fs::remove_dir_all(state_dir);
    }

    #[test]
    fn missing_server_returns_none_quickly() {
        let state_dir = std::env::temp_dir().join(format!(
            "dsearch-ipc-missing-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&state_dir).unwrap();
        let started = std::time::Instant::now();
        assert!(query_status(&state_dir, Duration::from_millis(100)).is_none());
        assert!(started.elapsed() < Duration::from_secs(2));
        let _ = std::fs::remove_dir_all(state_dir);
    }
}
