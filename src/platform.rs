//! OS-specific helpers. Every platform-divergent system call lives here so the
//! rest of the crate stays portable.

use std::fs::Metadata;
use std::path::Path;
use std::process::Command;

#[cfg(unix)]
pub fn file_identity(_path: &Path, meta: &Metadata) -> (u64, u64) {
    use std::os::unix::fs::MetadataExt;
    (meta.dev(), meta.ino())
}

/// Identity, attributes and (implicitly) size/mtime data for one directory
/// entry, gathered without opening the file itself.
#[cfg(windows)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DirEntryInfo {
    pub dev: u64,
    pub ino: u64,
    pub attributes: u32,
}

/// Attributes that mean "the content lives in the cloud" on Windows. Opening
/// such a file triggers a download (OneDrive Files On-Demand, Dropbox, ...).
pub fn is_placeholder_attributes(attributes: u32) -> bool {
    const FILE_ATTRIBUTE_OFFLINE: u32 = 0x0000_1000;
    const FILE_ATTRIBUTE_RECALL_ON_OPEN: u32 = 0x0004_0000;
    const FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS: u32 = 0x0040_0000;
    attributes
        & (FILE_ATTRIBUTE_OFFLINE
            | FILE_ATTRIBUTE_RECALL_ON_OPEN
            | FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS)
        != 0
}

#[cfg(windows)]
fn wide_path(path: &Path) -> Vec<u16> {
    use std::os::windows::ffi::OsStrExt;
    path.as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect()
}

#[cfg(all(windows, test))]
pub(crate) fn test_wide_path(path: &Path) -> Vec<u16> {
    wide_path(path)
}

#[cfg(windows)]
pub fn is_cloud_placeholder(path: &Path) -> bool {
    use windows_sys::Win32::Storage::FileSystem::GetFileAttributesW;
    let wide = wide_path(path);
    let attributes = unsafe { GetFileAttributesW(wide.as_ptr()) };
    attributes != u32::MAX && is_placeholder_attributes(attributes)
}

#[cfg(not(windows))]
pub fn is_cloud_placeholder(_path: &Path) -> bool {
    false
}

/// Placeholder check using cached directory attributes when available, and a
/// direct attribute query otherwise.
pub fn is_placeholder(path: &Path, attributes: Option<u32>) -> bool {
    match attributes {
        Some(attributes) => is_placeholder_attributes(attributes),
        None => is_cloud_placeholder(path),
    }
}

/// Enumerate one directory and return per-name identity/attributes without
/// opening every file. `None` means the filesystem does not support it, in
/// which case callers should fall back to [`file_identity`].
#[cfg(windows)]
pub fn directory_entry_info(
    dir: &Path,
) -> Option<std::collections::HashMap<std::ffi::OsString, DirEntryInfo>> {
    use std::ffi::OsString;
    use std::os::windows::ffi::OsStringExt;
    use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::Storage::FileSystem::{
        CreateFileW, FileIdBothDirectoryInfo, FileIdBothDirectoryRestartInfo,
        GetFileInformationByHandle, GetFileInformationByHandleEx, BY_HANDLE_FILE_INFORMATION,
        FILE_FLAG_BACKUP_SEMANTICS, FILE_ID_BOTH_DIR_INFO, FILE_SHARE_DELETE, FILE_SHARE_READ,
        FILE_SHARE_WRITE, OPEN_EXISTING,
    };

    const FILE_LIST_DIRECTORY: u32 = 0x0001;

    let wide = wide_path(dir);
    let handle = unsafe {
        CreateFileW(
            wide.as_ptr(),
            FILE_LIST_DIRECTORY,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS,
            std::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        return None;
    }

    let mut handle_info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
    let volume_serial = unsafe {
        if GetFileInformationByHandle(handle, &mut handle_info) == 0 {
            0
        } else {
            handle_info.dwVolumeSerialNumber as u64
        }
    };

    let mut buffer = vec![0u8; 64 * 1024];
    let mut entries = std::collections::HashMap::new();
    let mut class = FileIdBothDirectoryRestartInfo;
    loop {
        let ok = unsafe {
            GetFileInformationByHandleEx(
                handle,
                class,
                buffer.as_mut_ptr() as *mut core::ffi::c_void,
                buffer.len() as u32,
            )
        };
        if ok == 0 {
            break;
        }
        let mut offset = 0usize;
        while offset + std::mem::size_of::<FILE_ID_BOTH_DIR_INFO>() <= buffer.len() {
            let info = unsafe {
                std::ptr::read_unaligned(buffer.as_ptr().add(offset) as *const FILE_ID_BOTH_DIR_INFO)
            };
            let name_len = info.FileNameLength as usize / 2;
            let name_offset = offset + std::mem::offset_of!(FILE_ID_BOTH_DIR_INFO, FileName);
            if name_offset + name_len * 2 > buffer.len() {
                break;
            }
            let name_utf16 = unsafe {
                std::slice::from_raw_parts(buffer.as_ptr().add(name_offset) as *const u16, name_len)
            };
            let name: OsString = OsString::from_wide(name_utf16);
            if name != OsString::from(".") && name != OsString::from("..") {
                entries.insert(
                    name,
                    DirEntryInfo {
                        dev: volume_serial,
                        ino: info.FileId as u64,
                        attributes: info.FileAttributes,
                    },
                );
            }
            if info.NextEntryOffset == 0 {
                break;
            }
            offset += info.NextEntryOffset as usize;
        }
        class = FileIdBothDirectoryInfo;
    }

    unsafe {
        CloseHandle(handle);
    }
    Some(entries)
}

#[cfg(windows)]
pub fn file_identity(path: &Path, _meta: &Metadata) -> (u64, u64) {
    use std::os::windows::fs::OpenOptionsExt;
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Foundation::HANDLE;
    use windows_sys::Win32::Storage::FileSystem::{
        GetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION,
    };

    const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x0200_0000;
    let Ok(file) = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS)
        .open(path)
    else {
        return (0, 0);
    };
    let mut info: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
    let ok = unsafe { GetFileInformationByHandle(file.as_raw_handle() as HANDLE, &mut info) };
    if ok == 0 {
        return (0, 0);
    }
    let index = ((info.nFileIndexHigh as u64) << 32) | info.nFileIndexLow as u64;
    (info.dwVolumeSerialNumber as u64, index)
}

#[cfg(unix)]
pub fn process_alive(pid: i32) -> bool {
    pid > 0 && unsafe { libc::kill(pid, 0) } == 0
}

#[cfg(windows)]
pub fn process_alive(pid: i32) -> bool {
    use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
    use windows_sys::Win32::System::Threading::{GetExitCodeProcess, OpenProcess};

    const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
    const STILL_ACTIVE: u32 = 259;

    if pid <= 0 {
        return false;
    }
    let handle: HANDLE = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid as u32) };
    if handle.is_null() {
        return false;
    }
    let mut code: u32 = 0;
    let ok = unsafe { GetExitCodeProcess(handle, &mut code) };
    unsafe {
        CloseHandle(handle);
    }
    ok != 0 && code == STILL_ACTIVE
}

/// Ask a process to stop. Unix sends `SIGTERM`; Windows terminates it.
#[cfg(unix)]
pub fn terminate_process(pid: i32) -> bool {
    pid > 0 && unsafe { libc::kill(pid, libc::SIGTERM) } == 0
}

#[cfg(windows)]
pub fn terminate_process(pid: i32) -> bool {
    use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
    use windows_sys::Win32::System::Threading::{OpenProcess, TerminateProcess, PROCESS_TERMINATE};

    if pid <= 0 {
        return false;
    }
    let handle: HANDLE = unsafe { OpenProcess(PROCESS_TERMINATE, 0, pid as u32) };
    if handle.is_null() {
        return false;
    }
    let ok = unsafe { TerminateProcess(handle, 1) };
    unsafe {
        CloseHandle(handle);
    }
    ok != 0
}

/// Lower CPU and IO priority for the current process. Windows currently only
/// lowers CPU priority; IO priority is a Phase 3 item.
#[cfg(unix)]
pub fn lower_priority(nice_level: i32, ionice_idle: bool) {
    let clamped_nice = nice_level.clamp(0, 19);
    unsafe {
        libc::setpriority(libc::PRIO_PROCESS, 0, clamped_nice);
    }
    #[cfg(target_os = "linux")]
    if ionice_idle {
        const IOPRIO_WHO_PROCESS: libc::c_int = 1;
        const IOPRIO_CLASS_IDLE: libc::c_int = 3;
        const IOPRIO_CLASS_SHIFT: libc::c_int = 13;
        let ioprio = IOPRIO_CLASS_IDLE << IOPRIO_CLASS_SHIFT;
        unsafe {
            libc::syscall(libc::SYS_ioprio_set, IOPRIO_WHO_PROCESS, 0, ioprio);
        }
    }
}

#[cfg(windows)]
pub fn lower_priority(nice_level: i32, _ionice_idle: bool) {
    use windows_sys::Win32::System::Threading::{
        GetCurrentProcess, SetPriorityClass, PROCESS_CREATION_FLAGS,
    };

    const BELOW_NORMAL_PRIORITY_CLASS: PROCESS_CREATION_FLAGS = 0x0000_4000;
    if nice_level > 0 {
        unsafe {
            SetPriorityClass(GetCurrentProcess(), BELOW_NORMAL_PRIORITY_CLASS);
        }
    }
}

/// Detach a child process from the parent's console and process group so it
/// survives the parent exiting.
#[cfg(unix)]
pub fn detach(cmd: &mut Command) {
    use std::os::unix::process::CommandExt;
    cmd.process_group(0);
}

#[cfg(windows)]
pub fn detach(cmd: &mut Command) {
    use std::os::windows::process::CommandExt;
    const DETACHED_PROCESS: u32 = 0x0000_0008;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    cmd.creation_flags(DETACHED_PROCESS | CREATE_NO_WINDOW);
}

#[cfg(unix)]
pub fn current_rss_bytes() -> u64 {
    let Ok(status) = std::fs::read_to_string("/proc/self/status") else {
        return 0;
    };
    status
        .lines()
        .find_map(|line| {
            let value = line.strip_prefix("VmRSS:")?.split_whitespace().next()?;
            value.parse::<u64>().ok().map(|kib| kib * 1024)
        })
        .unwrap_or(0)
}

#[cfg(windows)]
pub fn current_rss_bytes() -> u64 {
    use windows_sys::Win32::System::ProcessStatus::{
        GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS,
    };
    use windows_sys::Win32::System::Threading::GetCurrentProcess;

    let mut counters: PROCESS_MEMORY_COUNTERS = unsafe { std::mem::zeroed() };
    counters.cb = std::mem::size_of::<PROCESS_MEMORY_COUNTERS>() as u32;
    let ok = unsafe { GetProcessMemoryInfo(GetCurrentProcess(), &mut counters, counters.cb) };
    if ok == 0 {
        return 0;
    }
    counters.WorkingSetSize as u64
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn unique_dir(name: &str) -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "dsearch-platform-{name}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn placeholder_bits_cover_offline_and_recall_states() {
        assert!(is_placeholder_attributes(0x0000_1000)); // offline
        assert!(is_placeholder_attributes(0x0004_0000)); // recall on open
        assert!(is_placeholder_attributes(0x0040_0000)); // recall on data access
        assert!(!is_placeholder_attributes(0x0000_0080)); // normal
        assert!(!is_placeholder_attributes(0x0000_0020)); // archive
    }

    #[cfg(windows)]
    #[test]
    fn directory_enumeration_matches_per_file_identity() {
        let root = unique_dir("dirinfo");
        fs::create_dir_all(root.join("sub")).unwrap();
        fs::write(root.join("a.txt"), b"alpha").unwrap();
        fs::write(root.join("sub/b.txt"), b"beta").unwrap();

        let entries = directory_entry_info(&root).expect("directory enumeration");
        for name in ["a.txt", "sub"] {
            let path = root.join(name);
            let meta = fs::metadata(&path).unwrap();
            let expected = file_identity(&path, &meta);
            let info = entries
                .get(&std::ffi::OsString::from(name))
                .unwrap_or_else(|| panic!("missing {name}"));
            assert_eq!(
                (info.dev, info.ino),
                expected,
                "identity mismatch for {name}"
            );
        }
        let _ = fs::remove_dir_all(root);
    }

    #[cfg(windows)]
    #[test]
    fn offline_attribute_is_reported_as_placeholder() {
        use windows_sys::Win32::Storage::FileSystem::{
            GetFileAttributesW, SetFileAttributesW, FILE_ATTRIBUTE_OFFLINE,
        };

        let root = unique_dir("offline");
        let file = root.join("cloud.txt");
        fs::write(&file, b"x").unwrap();
        let wide = wide_path(&file);
        let original = unsafe { GetFileAttributesW(wide.as_ptr()) };
        assert_ne!(original, u32::MAX);

        assert!(!is_cloud_placeholder(&file));
        let applied =
            unsafe { SetFileAttributesW(wide.as_ptr(), original | FILE_ATTRIBUTE_OFFLINE) };
        assert_ne!(applied, 0, "could not set the offline attribute");
        assert!(is_cloud_placeholder(&file));

        let entries = directory_entry_info(&root).unwrap();
        let info = entries
            .get(&std::ffi::OsString::from("cloud.txt"))
            .expect("cloud.txt in enumeration");
        assert!(is_placeholder_attributes(info.attributes));

        unsafe { SetFileAttributesW(wide.as_ptr(), original) };
        assert!(!is_cloud_placeholder(&file));
        let _ = fs::remove_dir_all(root);
    }
}
