use crate::domain::document::FileEntry;
use crate::ports::extractor::FileScanner;
use std::collections::HashSet;
use std::path::PathBuf;
use std::time::UNIX_EPOCH;
use walkdir::WalkDir;

pub struct WalkDirScanner {
    roots: Vec<PathBuf>,
    excluded_directories: HashSet<String>,
    excluded_extensions: HashSet<String>,
    include_hidden: bool,
    skip_cloud_placeholders: bool,
}

impl WalkDirScanner {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        roots: Vec<PathBuf>,
        excluded_directories: Vec<String>,
        excluded_extensions: Vec<String>,
        include_hidden: bool,
        skip_cloud_placeholders: bool,
    ) -> Self {
        Self {
            roots,
            excluded_directories: excluded_directories.into_iter().collect(),
            excluded_extensions: excluded_extensions
                .into_iter()
                .map(|ext| ext.trim_start_matches('.').to_ascii_lowercase())
                .collect(),
            include_hidden,
            skip_cloud_placeholders,
        }
    }

    fn should_skip_name(&self, name: &str) -> bool {
        name.is_empty()
            || (!self.include_hidden && name.starts_with('.'))
            || self.excluded_directories.contains(name)
    }
}

impl FileScanner for WalkDirScanner {
    fn scan(&self, max_depth: usize, max_results: usize) -> Vec<FileEntry> {
        let mut found = Vec::new();
        #[cfg(windows)]
        let mut identity_cache = DirInfoCache::default();
        for root in &self.roots {
            if !root.exists() {
                continue;
            }
            let iter = WalkDir::new(root)
                .max_depth(max_depth)
                .follow_links(false)
                .into_iter()
                .filter_entry(|entry| {
                    if entry.depth() == 0 {
                        return true;
                    }
                    entry
                        .file_name()
                        .to_str()
                        .map(|name| !self.should_skip_name(name))
                        .unwrap_or(false)
                });

            for entry in iter.flatten() {
                if entry.depth() == 0 {
                    continue;
                }
                let Ok(meta) = entry.metadata() else {
                    continue;
                };
                let is_dir = meta.is_dir();
                if !is_dir {
                    let excluded = entry
                        .path()
                        .extension()
                        .and_then(|ext| ext.to_str())
                        .map(|ext| self.excluded_extensions.contains(&ext.to_ascii_lowercase()))
                        .unwrap_or(false);
                    if excluded {
                        continue;
                    }
                }

                let (dev, ino, attributes) = {
                    #[cfg(windows)]
                    {
                        identity_cache.identity(entry.path(), &meta)
                    }
                    #[cfg(not(windows))]
                    {
                        let (dev, ino) = crate::platform::file_identity(entry.path(), &meta);
                        (dev, ino, None)
                    }
                };

                if !is_dir
                    && self.skip_cloud_placeholders
                    && crate::platform::is_placeholder(entry.path(), attributes)
                {
                    continue;
                }

                let mtime = meta
                    .modified()
                    .ok()
                    .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
                    .map(|duration| duration.as_nanos().min(i64::MAX as u128) as i64)
                    .unwrap_or(0);
                found.push(FileEntry {
                    path: entry.into_path(),
                    mtime,
                    size: if is_dir { 0 } else { meta.len() },
                    is_dir,
                    dev,
                    ino,
                });
                if found.len() >= max_results {
                    return found;
                }
            }
        }
        found
    }
}

/// Caches per-directory identity maps produced by the Windows directory
/// enumeration. `walkdir` visits files grouped by directory, so a small cache
/// keeps this to one enumeration per directory instead of one file open per
/// entry.
#[cfg(windows)]
#[derive(Default)]
struct DirInfoCache {
    maps: std::collections::HashMap<
        PathBuf,
        Option<std::collections::HashMap<std::ffi::OsString, crate::platform::DirEntryInfo>>,
    >,
    order: std::collections::VecDeque<PathBuf>,
}

#[cfg(windows)]
impl DirInfoCache {
    const MAX_DIRS: usize = 64;

    fn identity(
        &mut self,
        path: &std::path::Path,
        meta: &std::fs::Metadata,
    ) -> (u64, u64, Option<u32>) {
        let Some(parent) = path.parent() else {
            let (dev, ino) = crate::platform::file_identity(path, meta);
            return (dev, ino, None);
        };
        if !self.maps.contains_key(parent) {
            let map = crate::platform::directory_entry_info(parent);
            self.maps.insert(parent.to_path_buf(), map);
            self.order.push_back(parent.to_path_buf());
            while self.order.len() > Self::MAX_DIRS {
                if let Some(old) = self.order.pop_front() {
                    self.maps.remove(&old);
                }
            }
        }
        if let Some(Some(map)) = self.maps.get(parent) {
            if let Some(name) = path.file_name() {
                if let Some(info) = map.get(name) {
                    return (info.dev, info.ino, Some(info.attributes));
                }
            }
        }
        let (dev, ino) = crate::platform::file_identity(path, meta);
        (dev, ino, None)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn excluded_names_and_extensions_are_filtered() {
        let scanner = WalkDirScanner::new(
            vec![PathBuf::from("/data")],
            vec!["node_modules".into()],
            vec![".TMP".into()],
            false,
            true,
        );
        assert!(scanner.should_skip_name("node_modules"));
        assert!(scanner.should_skip_name(".git"));
        assert!(!scanner.should_skip_name("notes"));
        assert!(scanner.excluded_extensions.contains(&"tmp".to_string()));
    }

    #[test]
    fn placeholder_attribute_bits_are_recognised() {
        assert!(crate::platform::is_placeholder_attributes(0x0000_1000));
        assert!(crate::platform::is_placeholder_attributes(0x0004_0000));
        assert!(crate::platform::is_placeholder_attributes(0x0040_0000));
        assert!(!crate::platform::is_placeholder_attributes(0x0000_0020));
    }

    #[cfg(windows)]
    #[test]
    fn scan_skips_offline_placeholders_only_when_configured() {
        use std::fs;
        use windows_sys::Win32::Storage::FileSystem::{
            GetFileAttributesW, SetFileAttributesW, FILE_ATTRIBUTE_OFFLINE,
        };

        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root = std::env::temp_dir().join(format!(
            "dsearch-scan-placeholder-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&root).unwrap();
        let local = root.join("local.md");
        let cloud = root.join("cloud.md");
        fs::write(&local, b"local").unwrap();
        fs::write(&cloud, b"cloud").unwrap();

        let wide = crate::platform::test_wide_path(&cloud);
        let original = unsafe { GetFileAttributesW(wide.as_ptr()) };
        let applied =
            unsafe { SetFileAttributesW(wide.as_ptr(), original | FILE_ATTRIBUTE_OFFLINE) };
        assert_ne!(applied, 0);

        let scanner =
            |skip| WalkDirScanner::new(vec![root.clone()], Vec::new(), Vec::new(), false, skip);
        let included = scanner(false).scan(4, 100);
        assert_eq!(included.len(), 2);
        let filtered = scanner(true).scan(4, 100);
        assert_eq!(filtered.len(), 1);
        assert!(filtered[0].path.ends_with("local.md"));

        unsafe { SetFileAttributesW(wide.as_ptr(), original) };
        let _ = fs::remove_dir_all(root);
    }
}
