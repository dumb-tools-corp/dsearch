#[cfg(target_os = "linux")]
use crate::adapters::fs::inotify::LinuxInotifyWatcher;
#[cfg(not(target_os = "linux"))]
use crate::adapters::fs::notify_watcher::NotifyWatcher;
#[cfg(not(target_os = "linux"))]
use crate::adapters::fs::poll::PollingWatcher;
use crate::adapters::fs::scanner::WalkDirScanner;
use crate::adapters::fs::text_extract::CompositeTextExtractor;
use crate::adapters::ml::embeddings::FastEmbedProvider;
use crate::adapters::ml::rust_ocr::RustOcrProvider;
use crate::adapters::sqlite::repo::SqliteIndexRepository;
use crate::application::sync_service::SyncService;
use crate::application::watcher_service::WatcherService;
use crate::config::AppConfig;
use crate::error::Result;
use crate::ports::watcher::FsWatcher;
use clap::Args;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

#[derive(Args, Debug)]
pub struct DaemonArgs {
    #[arg(long)]
    pub no_images: bool,
}

pub fn run(args: DaemonArgs, cfg: &AppConfig) -> Result<()> {
    let running = Arc::new(AtomicBool::new(true));
    let r_flag = Arc::clone(&running);
    let _ = ctrlc::set_handler(move || r_flag.store(false, Ordering::SeqCst));

    let repo = SqliteIndexRepository::open(&cfg.db_path)?;
    let scanner = WalkDirScanner::new(
        cfg.search_roots.clone(),
        cfg.settings.search.excluded_directories.clone(),
        cfg.settings.search.excluded_extensions.clone(),
        cfg.settings.search.include_hidden,
        cfg.settings.search.skip_cloud_placeholders,
    );
    let extractor = CompositeTextExtractor {
        images: cfg.settings.indexing.images.clone(),
        notes: cfg.settings.indexing.notes.clone(),
        documents: cfg.settings.indexing.documents.clone(),
    };
    let idle_timeout =
        std::time::Duration::from_secs(cfg.settings.resources.model_idle_timeout_seconds);
    let ml = RustOcrProvider::with_idle_timeout(
        cfg.models_dir.clone(),
        cfg.inference_threads,
        cfg.settings.indexing.images.captions,
        cfg.settings.models.ocr_printed.clone().into(),
        cfg.settings.models.ocr_formula.clone().into(),
        idle_timeout,
    )
    .with_handwriting_model_dir(cfg.settings.models.ocr_handwriting.clone().into());
    let embeddings = FastEmbedProvider::with_idle_timeout(
        cfg.models_dir.clone(),
        cfg.inference_threads,
        idle_timeout,
    );
    let sync_service = SyncService::new(cfg, &repo, &scanner, &extractor, &ml, &ml, &embeddings);
    #[cfg(target_os = "linux")]
    let mut watcher: Box<dyn FsWatcher> = Box::new(LinuxInotifyWatcher::new(
        cfg.search_roots.clone(),
        cfg.settings.search.excluded_directories.clone(),
        cfg.settings.search.include_hidden,
        cfg.settings.search.scan_max_depth,
    )?);
    #[cfg(not(target_os = "linux"))]
    let mut watcher: Box<dyn FsWatcher> = match NotifyWatcher::new(
        cfg.search_roots.clone(),
        cfg.settings.search.excluded_directories.clone(),
        cfg.settings.search.include_hidden,
        cfg.settings.search.scan_max_depth,
    ) {
        Ok(watcher) => Box::new(watcher),
        Err(error) => {
            eprintln!("native filesystem watcher unavailable ({error}); falling back to polling");
            Box::new(PollingWatcher::new(
                cfg.search_roots.clone(),
                cfg.settings.search.excluded_directories.clone(),
                cfg.settings.search.include_hidden,
                cfg.settings.search.scan_max_depth,
            ))
        }
    };
    let mut daemon = WatcherService::new(
        cfg,
        &repo,
        &sync_service,
        watcher.as_mut(),
        !args.no_images && cfg.settings.indexing.images.enabled,
    );
    daemon.serve_forever(running)
}
